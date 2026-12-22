import Foundation

extension A2UIDocument {
    /// A2UI 1.0 component-level catalog selection. This is a local identifier.
    /// Only Basic components can omit @catalogId on the supported surfaces.
    static let visualCatalog = "urn:mimi:visuals:1"

    private static func reference(_ value: Any?) throws -> String {
        guard let id = value as? String, validName(id, component: true) else { throw Failure.malformed }
        return id
    }

    private static func color(_ value: Any?) throws -> UInt32 {
        guard let text = value as? String, text.utf8.count == 7, text.first == "#",
              text.dropFirst().allSatisfy(\.isHexDigit),
              let rgb = UInt32(text.dropFirst(), radix: 16) else { throw Failure.malformed }
        return rgb
    }

    /// During replay validate every definition, including components replaced
    /// later. Bindings and cross-references are resolved on the complete tree.
    static func visualNode(_ item: Object, model: Object?) throws -> A2UISurface.Node? {
        let shared: Set<String> = ["id", "component", "@catalogId"]
        switch item["component"] as? String {
        case "Illustration":
            try checkKeys(item, shared.union(["label", "gradient", "layers", "aspect", "child"]))
            guard let gradient = item["gradient"] as? [Any], (2...4).contains(gradient.count),
                  let layers = (item["layers"] ?? [Object]()) as? [Object] else { throw Failure.malformed }
            guard layers.count <= 32 else { throw Failure.limit }
            let aspect = try number(item["aspect"] ?? 2.2)
            guard (1...3).contains(aspect) else { throw Failure.malformed }
            return .illustration(try .init(
                label: string(item["label"]), gradient: gradient.map(color),
                layers: layers.map(layer), aspect: aspect, child: item["child"].map(reference)
            ))
        case "ProgressRing":
            try checkKeys(item, shared.union(["label", "tint", "value", "source"]))
            let input: A2UISurface.Ring.Input
            if let source = item["source"] {
                guard item["value"] == nil else { throw Failure.malformed }
                input = .field(try reference(source))
            } else {
                let fraction = try number(item["value"])
                guard (0...1).contains(fraction) else { throw Failure.malformed }
                input = .fraction(fraction)
            }
            return .ring(try .init(input: input, label: string(item["label"], limit: 32),
                                   tint: color(item["tint"] ?? "#20574D")))
        case "Countdown":
            try checkKeys(item, shared.union(["label", "value", "unit"]))
            guard let name = item["unit"] as? String,
                  let unit = A2UISurface.IntervalUnit(rawValue: name) else { throw Failure.malformed }
            let id = try reference(item["id"])
            let label = try string(item["label"])
            let binding = try path(item["value"])
            if binding != nil && model == nil { return nil } // Deferred until the complete model is available.
            let amount = try number(resolve(item["value"], model: model ?? [:]))
            guard unit.accepts(amount) else { throw Failure.malformed }
            return .field(.init(id: id, label: label, path: binding, kind: .countdown(unit), initial: .number(amount)))
        case "Presets":
            try checkKeys(item, shared.union(["target", "values", "label"]))
            guard let data = item["values"] as? [Any], (2...6).contains(data.count) else { throw Failure.malformed }
            let values = try data.map(number)
            guard Set(values.map(A2UISurface.Field.visibleNumber)).count == values.count else { throw Failure.malformed }
            let label: String?
            if let rawLabel = item["label"] {
                if try path(rawLabel) != nil {
                    if model == nil { return nil }
                    label = try string(resolve(rawLabel, model: model ?? [:]))
                } else {
                    label = try string(rawLabel)
                }
            } else {
                label = nil
            }
            return .presets(try .init(target: reference(item["target"]), values: values, label: label))
        case "Conditional":
            try checkKeys(item, shared.union(["source", "equals", "child", "otherwise"]))
            return .conditional(try .init(source: reference(item["source"]), equals: string(item["equals"]),
                                          child: reference(item["child"]), otherwise: item["otherwise"].map(reference)))
        default: throw Failure.unsupported
        }
    }

    private static func layer(_ object: Object) throws -> A2UISurface.Illustration.Layer {
        func coordinates(_ raw: Any?) throws -> [Double] {
            guard let list = raw as? [Any] else { throw Failure.malformed }
            guard list.count <= 128 else { throw Failure.limit }
            let values = try list.map(number)
            guard values.allSatisfy({ (0...1_000).contains($0) }) else { throw Failure.malformed }
            return values
        }
        if let raw = object["circle"] {
            try checkKeys(object, ["circle", "fill"])
            let point = try coordinates(raw)
            guard point.count == 3, point[2] > 0 else { throw Failure.malformed }
            return .circle(x: point[0], y: point[1], radius: point[2], fill: try color(object["fill"]))
        }
        if let raw = object["polygon"] {
            try checkKeys(object, ["polygon", "fill"])
            let points = try coordinates(raw)
            guard points.count >= 6, points.count.isMultiple(of: 2) else { throw Failure.malformed }
            return .polygon(points, fill: try color(object["fill"]))
        }
        try checkKeys(object, ["curve", "stroke", "width"])
        let points = try coordinates(object["curve"])
        let width = try number(object["width"])
        guard points.count >= 6, (points.count - 2).isMultiple(of: 4),
              (1...32).contains(width) else { throw Failure.malformed }
        return .curve(points, stroke: try color(object["stroke"]), width: width)
    }

    static func validateVisuals(_ nodes: [String: A2UISurface.Node]) throws {
        var points = 0
        var drawings = 0
        var rings = 0
        var timers = 0
        for node in nodes.values {
            switch node {
            case .illustration(let image):
                drawings += 1
                points += image.layers.reduce(0) { $0 + $1.pointCount }
                if let child = image.child {
                    guard case .ring = nodes[child] else { throw Failure.unsupported }
                }
            case .ring(let ring):
                rings += 1
                if case .field(let id) = ring.input {
                    guard case .field(let field) = nodes[id], A2UISurface.Ring.accepts(field) else {
                        throw Failure.malformed
                    }
                }
            case .field(let field):
                if field.intervalUnit != nil { timers += 1 }
            case .conditional(let condition):
                guard case .field(let field) = nodes[condition.source],
                      case .picker(let options, false) = field.kind,
                      options.contains(where: { $0.value == condition.equals }) else { throw Failure.malformed }
            case .presets(let presets):
                guard case .field(let field) = nodes[presets.target],
                      presets.values.allSatisfy({ field.accepts(.number($0)) }) else { throw Failure.malformed }
            default: break
            }
        }
        guard points <= 512, drawings <= 4, rings <= 6, timers <= 2 else { throw Failure.limit }
    }
}
