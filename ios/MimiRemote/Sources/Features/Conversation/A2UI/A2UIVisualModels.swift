import Foundation

/// Mimi 本地视觉扩展目录（`urn:mimi:visuals:1`）的值类型模型。
/// 所有引用均为同一棵已校验组件树内的本地组件 ID，不加载外部资源、脚本或 URL。
enum A2UIIntervalUnit: String, Equatable, Sendable {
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

struct A2UIIllustration: Equatable, Sendable {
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

struct A2UIProgressRing: Equatable, Sendable {
    enum Input: Equatable, Sendable {
        case field(String)
        case fraction(Double)
    }

    let input: Input
    let label: String
    let tint: UInt32

    static func accepts(_ kind: A2UIFieldControlKind) -> Bool {
        switch kind {
        case .slider, .countdown:
            return true
        case .singlePicker(let options):
            return options.allSatisfy { choiceFraction($0.value) != nil }
        case .multiPicker:
            return true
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

struct A2UIPresets: Equatable, Sendable {
    let target: String
    let values: [Double]
    let label: String?
}

struct A2UIConditional: Equatable, Sendable {
    let source: String
    let equals: String
    let child: String
    let otherwise: String?
}

/// 经严格校验后随 `A2UIValidatedDocument` 一并冻结的视觉组件元信息。
struct A2UIVisualDocumentData: Equatable, Sendable {
    let illustrations: [String: A2UIIllustration]
    let rings: [String: A2UIProgressRing]
    let presets: [String: A2UIPresets]
    let conditionals: [String: A2UIConditional]
    let coverTint: UInt32?

    static let empty = A2UIVisualDocumentData(
        illustrations: [:],
        rings: [:],
        presets: [:],
        conditionals: [:],
        coverTint: nil
    )

    var isEmpty: Bool {
        illustrations.isEmpty && rings.isEmpty && presets.isEmpty && conditionals.isEmpty
    }
}
