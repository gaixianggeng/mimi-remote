import CoreFoundation
import Foundation

extension A2UIDocument {
    static func string(_ raw: Any?, limit: Int = 96, multiline: Bool = false) throws -> String {
        guard let text = raw as? String, !text.isEmpty, text.utf8.count <= limit * 4, text.count <= limit,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              multiline || text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              text.unicodeScalars.allSatisfy({
                  !$0.properties.isBidiControl && (!CharacterSet.controlCharacters.contains($0)
                      && !CharacterSet.newlines.contains($0) || (multiline && $0 == "\n"))
              }) else { throw Failure.malformed }
        return text
    }

    static func number(_ raw: Any?) throws -> Double {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, abs(n.doubleValue) <= 1_000_000 else { throw Failure.malformed }
        return n.doubleValue
    }

    static func path(_ raw: Any?) throws -> String? {
        guard let object = raw as? Object else { return nil }
        guard object.count == 1, let pointer = object["@path"] as? String else { throw Failure.unsupported }
        _ = try segments(pointer)
        return pointer
    }

    static func resolve(_ raw: Any?, model: Object) throws -> Any {
        guard let raw else { throw Failure.malformed }
        guard let pointer = try path(raw) else { return raw }
        var result: Any = model
        for key in try segments(pointer) {
            guard let value = (result as? Object)?[key] else { throw Failure.malformed }
            result = value
        }
        return result
    }

    /// Validate the allowlist even if a later line replaces this component.
    static func validateComponent(_ item: Object) throws {
        if let declared = item["@catalogId"] {
            if declared as? String == visualCatalog {
                _ = try visualNode(item, model: nil)
                return
            }
            guard declared as? String == catalog else { throw Failure.unsupported }
        }
        let shared: Set<String> = ["id", "component", "@catalogId"]
        switch item["component"] as? String {
        case "Column", "Row":
            try checkKeys(item, shared.union(["children"]))
            guard let children = item["children"] as? [String], !children.isEmpty, children.count <= 64,
                  children.allSatisfy({ validName($0, component: true) }) else { throw Failure.malformed }
        case "Text":
            try checkKeys(item, shared.union(["text", "variant"]))
            guard let variant = (item["variant"] ?? "body") as? String,
                  A2UISurface.TextStyle(rawValue: variant) != nil else {
                throw Failure.unsupported
            }
            if try path(item["text"]) == nil { _ = try string(item["text"], limit: 512, multiline: true) }
        case "Divider":
            try checkKeys(item, shared.union(["axis"]))
            guard (item["axis"] ?? "horizontal") as? String == "horizontal" else { throw Failure.unsupported }
        case "ChoicePicker":
            try checkKeys(item, shared.union(["label", "variant", "options", "value", "displayStyle"]))
            guard let options = item["options"] as? [Object], (2...12).contains(options.count),
                  ["mutuallyExclusive", "multipleSelection"].contains((item["variant"] ?? "mutuallyExclusive") as? String ?? ""),
                  ["checkbox", "chips"].contains((item["displayStyle"] ?? "checkbox") as? String ?? "") else {
                throw Failure.unsupported
            }
            for option in options {
                try checkKeys(option, ["label", "value"])
                _ = try string(option["value"])
                if try path(option["label"]) == nil { _ = try string(option["label"]) }
            }
            if try path(item["label"]) == nil { _ = try string(item["label"]) }
            if try path(item["value"]) == nil, !(item["value"] is [String]) { throw Failure.malformed }
        case "Slider":
            try checkKeys(item, shared.union(["label", "min", "max", "steps", "value"]))
            if try path(item["label"]) == nil { _ = try string(item["label"]) }
            if try path(item["value"]) == nil { _ = try number(item["value"]) }
            _ = try scale(item)
        default: throw Failure.unsupported
        }
    }

    private static func scale(_ item: Object) throws -> A2UISurface.Scale {
        let minimum = try number(item["min"] ?? 0)
        let maximum = try number(item["max"])
        guard maximum - minimum >= 0.000001 else { throw Failure.malformed }
        guard let steps = item["steps"] else { return .init(min: minimum, max: maximum, divisions: nil) }
        let divisions = try number(steps)
        guard (1...1_000).contains(divisions), divisions == divisions.rounded(),
              (maximum - minimum) / divisions >= 0.000001 else { throw Failure.malformed }
        return .init(min: minimum, max: maximum, divisions: Int(divisions))
    }

    static func makeNode(_ id: String, _ item: Object, model: Object) throws -> A2UISurface.Node {
        if item["@catalogId"] as? String == visualCatalog {
            guard let node = try visualNode(item, model: model) else { throw Failure.malformed }
            return node
        }
        switch item["component"] as? String {
        case "Column", "Row":
            guard let ids = item["children"] as? [String] else { throw Failure.malformed }
            return item["component"] as? String == "Column" ? .column(ids) : .row(ids)
        case "Divider": return .divider
        case "Text":
            let text = try string(resolve(item["text"], model: model), limit: 512, multiline: true)
            guard let style = A2UISurface.TextStyle(rawValue: (item["variant"] ?? "body") as? String ?? "") else {
                throw Failure.unsupported
            }
            return .text(text, style: style)
        case "ChoicePicker":
            guard let options = item["options"] as? [Object],
                  let choice = try resolve(item["value"], model: model) as? [String] else { throw Failure.malformed }
            let choices = try options.map {
                try A2UISurface.Option(value: string($0["value"]), label: string(resolve($0["label"], model: model)))
            }
            guard Set(choices.map(\.value)).count == choices.count,
                  Set(choices.map(\.label)).count == choices.count else { throw Failure.malformed }
            let multiple = item["variant"] as? String == "multipleSelection"
            let label = try string(resolve(item["label"], model: model))
            return .field(try .init(id: id, label: label, path: path(item["value"]),
                                    kind: .picker(choices, multiple: multiple), initial: .choices(choice),
                                    chips: item["displayStyle"] as? String == "chips"))
        case "Slider":
            let label = try string(resolve(item["label"], model: model))
            let value = try number(resolve(item["value"], model: model))
            return .field(try .init(id: id, label: label, path: path(item["value"]), kind: .slider(scale(item)),
                                    initial: .number(value)))
        default: throw Failure.unsupported
        }
    }
}
