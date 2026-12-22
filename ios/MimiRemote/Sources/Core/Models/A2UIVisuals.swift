import Foundation

/// Values known to Mimi's visual catalog. Every reference is a component ID
/// in the same validated tree. No drawing assets, scripts or URLs are loaded.
extension A2UISurface {
    struct Illustration: Equatable, Sendable {
        enum Layer: Equatable, Sendable {
            case circle(x: Double, y: Double, radius: Double, fill: UInt32)
            case polygon([Double], fill: UInt32)
            case curve([Double], stroke: UInt32, width: Double)

            var pointCount: Int {
                switch self {
                case .circle: 1
                case .polygon(let points, _), .curve(let points, _, _): points.count / 2
                }
            }
        }

        let label: String
        let gradient: [UInt32]
        let layers: [Layer]
        let aspect: Double
        let child: String?
    }

    struct Ring: Equatable, Sendable {
        enum Input: Equatable, Sendable {
            case field(String)
            case fraction(Double)
        }
        let input: Input
        let label: String
        let tint: UInt32

        static func accepts(_ field: Field) -> Bool {
            switch field.kind {
            case .slider, .countdown:
                return true
            case .picker(let options, let multiple):
                return multiple || options.allSatisfy { choiceFraction($0.value) != nil }
            }
        }

        /// Parse a single-select ChoicePicker option value for a ProgressRing:
        /// either a 0...1 decimal fraction ("0.25", "1") or a 0%...100% percentage ("25%", "100%").
        static func choiceFraction(_ raw: String) -> Double? {
            let isPercent = raw.hasSuffix("%")
            let body = isPercent ? String(raw.dropLast()) : raw
            guard !body.isEmpty, body.first != ".", body.last != "." else { return nil }
            var sawDot = false
            for byte in body.utf8 {
                if byte == 46 {
                    guard !sawDot else { return nil }
                    sawDot = true
                } else if !(48...57).contains(byte) {
                    return nil
                }
            }
            guard let value = Double(body), value.isFinite else { return nil }
            if isPercent {
                guard (0...100).contains(value) else { return nil }
                return value / 100
            }
            guard (0...1).contains(value) else { return nil }
            return value
        }
    }

    struct Branch: Equatable, Sendable {
        let source: String
        let equals: String
        let child: String
        let otherwise: String?
    }

    struct Presets: Equatable, Sendable {
        let target: String
        let values: [Double]
        let label: String?
    }

    enum IntervalUnit: String, Equatable, Sendable {
        case minutes, seconds

        var seconds: Int { self == .minutes ? 60 : 1 }

        func accepts(_ number: Double) -> Bool {
            number.isFinite && number.rounded() == number && (1...Double(86_400 / seconds)).contains(number)
        }

        func display(_ number: Double) -> String {
            guard accepts(number) else { return "" }
            return switch self {
            case .minutes: L10n.plural("ui.minutes_count", count: Int(number))
            case .seconds: L10n.plural("ui.seconds_count", count: Int(number))
            }
        }
    }

    var cover: Illustration? {
        guard case .column(let ids) = nodes["root"], let first = ids.first,
              case .illustration(let image) = nodes[first] else { return nil }
        return image
    }
}

extension A2UISurface.Field {
    var intervalUnit: A2UISurface.IntervalUnit? {
        if case .countdown(let unit) = kind { return unit }
        return nil
    }
}

extension A2UIForm {
    func hasVisibleRing(for field: String, in id: String = "root") -> Bool {
        switch surface.nodes[id] {
        case .column(let ids), .row(let ids):
            return ids.contains { hasVisibleRing(for: field, in: $0) }
        case .conditional(let branch):
            guard let child = activeChild(branch) else { return false }
            return hasVisibleRing(for: field, in: child)
        case .illustration(let image):
            guard let child = image.child else { return false }
            return hasVisibleRing(for: field, in: child)
        case .ring(let ring): return ring.input == .field(field)
        default: return false
        }
    }

    func activeChild(_ branch: A2UISurface.Branch) -> String? {
        guard case .field(let field) = surface.nodes[branch.source],
              case .choices(let selection) = value(for: field) else { return nil }
        return selection.contains(branch.equals) ? branch.child : branch.otherwise
    }

    func fraction(for ring: A2UISurface.Ring) -> Double? {
        switch ring.input {
        case .fraction(let value): return value
        case .field(let id):
            guard case .field(let field) = surface.nodes[id] else { return nil }
            switch (field.kind, value(for: field)) {
            case (.slider(let scale), .number(let value)):
                return min(1, max(0, (value - scale.min) / (scale.max - scale.min)))
            case (.picker(let options, let multiple), .choices(let selection)):
                if multiple {
                    guard !options.isEmpty else { return nil }
                    return min(1, max(0, Double(selection.count) / Double(options.count)))
                }
                guard let chosen = selection.first else { return 0 }
                return A2UISurface.Ring.choiceFraction(chosen)
            default:
                return nil
            }
        }
    }
}
