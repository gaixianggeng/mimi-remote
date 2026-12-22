import CoreFoundation
import CryptoKit
import Foundation

/// Local A2UI 1.0 file profile. A file is a single ordered replay, not a live channel.
/// Decode into a temporary document and publish only a complete, validated surface.
enum A2UIDocument {
    static let catalog = "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"
    static let byteLimit = 128 * 1_024
    static let messageLimit = 64 * 1_024

    enum Failure: Error, Equatable {
        case malformed, unsupported, limit
    }

    typealias Object = [String: Any]

    static func decode(_ bytes: Data) throws -> A2UISurface? {
        guard bytes.count <= byteLimit else { throw Failure.limit }
        guard !bytes.isEmpty, String(data: bytes, encoding: .utf8) != nil else { throw Failure.malformed }
        var replay = Replay()
        var count = 0
        for line in bytes.split(separator: 10) {
            try Task.checkCancellation()
            guard line.count <= messageLimit else { throw Failure.limit }
            if line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) { continue }
            count += 1
            guard count <= 32 else { throw Failure.limit }
            guard let message = try? JSONSerialization.jsonObject(with: Data(line)) as? Object else {
                throw Failure.malformed
            }
            try replay.apply(message)
        }
        guard count > 0 else { throw Failure.malformed }
        guard let id = replay.surface else { return nil } // Explicit deleteSurface.
        return try replay.resolve(id: id, version: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }

    private struct Replay {
        var surface: String?
        var generation = 0
        var components: [String: Object] = [:]
        var model: Object = [:]

        mutating func apply(_ message: Object) throws {
            guard message.count == 2, message["version"] as? String == "1.0",
                  let event = message.keys.first(where: { $0 != "version" }),
                  let payload = message[event] as? Object,
                  let id = payload["surfaceId"] as? String, validName(id) else { throw Failure.malformed }
            guard event == "createSurface" || id == surface else { throw Failure.malformed }
            switch event {
            case "createSurface":
                try checkKeys(payload, ["surfaceId", "catalogId", "components", "dataModel", "sendDataModel"])
                guard surface == nil else { throw Failure.malformed }
                guard payload["catalogId"] as? String == catalog else { throw Failure.unsupported }
                if let send = payload["sendDataModel"] {
                    guard CFGetTypeID(send as CFTypeRef) == CFBooleanGetTypeID(), send as? Bool == false
                    else { throw Failure.unsupported }
                }
                surface = id
                generation += 1
                if let data = payload["dataModel"] {
                    guard let data = data as? Object else { throw Failure.malformed }
                    try validateModel(data)
                    model = data
                }
                if let items = payload["components"] { try replace(items) }
            case "updateComponents":
                try checkKeys(payload, ["surfaceId", "components"])
                guard let items = payload["components"] else { throw Failure.malformed }
                try replace(items)
            case "updateDataModel":
                try checkKeys(payload, ["surfaceId", "path", "value"])
                guard let value = payload["value"], let pointer = (payload["path"] ?? "/") as? String
                else { throw Failure.malformed }
                try validateModel(value)
                if pointer == "/" {
                    guard let data = value as? Object else { throw Failure.malformed }
                    model = data
                } else {
                    let path = try segments(pointer)
                    try Self.assign(value, at: path[...], in: &model)
                }
            case "deleteSurface":
                try checkKeys(payload, ["surfaceId"])
                surface = nil
                components.removeAll()
                model.removeAll()
            default: throw Failure.unsupported
            }
        }

        private static func assign(_ value: Any, at path: ArraySlice<String>, in object: inout Object) throws {
            guard let key = path.first else { throw Failure.malformed }
            if path.count == 1 {
                object[key] = value is NSNull ? nil : value
            } else {
                guard var nested = (object[key] ?? Object()) as? Object else { throw Failure.malformed }
                try assign(value, at: path.dropFirst(), in: &nested)
                object[key] = nested
            }
        }

        mutating func replace(_ raw: Any) throws {
            guard let items = raw as? [Object], !items.isEmpty else { throw Failure.malformed }
            guard items.count <= 64 else { throw Failure.limit }
            var changed = Set<String>()
            for item in items {
                guard let id = item["id"] as? String, validName(id, component: true),
                      changed.insert(id).inserted else { throw Failure.malformed }
                try validateComponent(item)
                components[id] = item
            }
            guard components.count <= 64 else { throw Failure.limit }
        }

        func resolve(id: String, version: String) throws -> A2UISurface {
            var nodes: [String: A2UISurface.Node] = [:]
            var fields = [A2UISurface.Field]()
            var bindings = Set<String>()
            var labels = Set<String>()
            var size = 0
            func visit(_ key: String, depth: Int, conditional: Bool = false) throws {
                guard depth <= 8 else { throw Failure.limit }
                guard let object = components[key], nodes[key] == nil else { throw Failure.malformed }
                let node = try makeNode(key, object, model: model)
                nodes[key] = node // Reject cycles and repeated references before recursing.
                switch node {
                case .column(let children), .row(let children):
                    for child in children { try visit(child, depth: depth + 1, conditional: conditional) }
                case .illustration(let image):
                    size += image.label.utf8.count
                    if let child = image.child { try visit(child, depth: depth + 1, conditional: conditional) }
                case .ring(let ring): size += ring.label.utf8.count
                case .conditional(let branch):
                    try visit(branch.child, depth: depth + 1, conditional: true)
                    if let other = branch.otherwise { try visit(other, depth: depth + 1, conditional: true) }
                case .presets(let presets):
                    if let label = presets.label { size += label.utf8.count }
                case .field(let field):
                    // Every editable value included in a quote must always be visible.
                    guard !conditional else { throw Failure.unsupported }
                    if let path = field.path, !bindings.insert(path).inserted { throw Failure.malformed }
                    guard labels.insert(field.label).inserted, field.accepts(field.initial) else { throw Failure.malformed }
                    fields.append(field)
                    size += field.label.utf8.count
                    if case .picker(let options, _) = field.kind {
                        for option in options { size += option.label.utf8.count }
                    }
                case .text(let text, _): size += text.utf8.count
                case .divider: break
                }
                guard size <= 16_384, fields.count <= 12 else { throw Failure.limit }
            }
            try visit("root", depth: 1)
            guard nodes.count == components.count else { throw Failure.malformed }
            try validateVisuals(nodes)
            return A2UISurface(id: id, generation: generation, version: version, nodes: nodes, fields: fields)
        }
    }

    static func checkKeys(_ object: Object, _ allowed: Set<String>) throws {
        guard Set(object.keys).isSubset(of: allowed) else { throw Failure.unsupported }
    }

    static func validName(_ text: String, component: Bool = false) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 64 else { return false }
        if component, text.first?.isNumber == true || text.first == "-" { return false }
        return text.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) ||
                $0 == 95 || $0 == 45
        }
    }

    static func segments(_ pointer: String) throws -> [String] {
        guard pointer.hasPrefix("/"), pointer.utf8.count <= 256 else { throw Failure.malformed }
        let parts = pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= 8, parts.allSatisfy({ validName($0) }) else { throw Failure.malformed }
        return parts
    }

    private static func validateModel(_ value: Any, depth: Int = 0) throws {
        guard depth <= 8 else { throw Failure.limit }
        if let object = value as? Object {
            guard object.count <= 64, object.keys.allSatisfy({ validName($0) }) else { throw Failure.unsupported }
            for item in object.values { try validateModel(item, depth: depth + 1) }
        } else if let list = value as? [Any] {
            guard list.count <= 64 else { throw Failure.limit }
            for item in list { try validateModel(item, depth: depth + 1) }
        }
    }
}
