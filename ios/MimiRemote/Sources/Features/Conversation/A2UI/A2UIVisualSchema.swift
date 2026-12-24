import A2UICore
import Foundation
import JSONSchema
import OrderedJSON

/// `urn:mimi:visuals:1` 官方扩展目录定义与严格参数解析。
///
/// 通过 Google A2UI Swift 0.14.0 的 `Catalog` + `AnyComponentAPI` 注册，
/// 让 `MessageProcessor(catalogs: ..., validationConfig: .strict)` 原生执行
/// JSON Schema 2020-12 校验与组件图拓扑追踪（`child`/`otherwise` 使用 `ComponentId` 引用）。
enum A2UIVisualSchema {
    static let catalogID = "urn:mimi:visuals:1"

    static let allowedComponents: Set<String> = [
        "Illustration",
        "ProgressRing",
        "Countdown",
        "Presets",
        "Conditional",
    ]

    enum Limits {
        static let maxIllustrations = 4
        static let maxLayersPerIllustration = 32
        static let maxPointsPerTree = 512
        static let maxRings = 6
        static let maxCountdowns = 2
        static let maxRingLabelLength = 32
        static let maxLabelLength = 96
        static let maxCoordinatesPerLayer = 128
        static let minPresets = 2
        static let maxPresets = 6
        static let maxSeconds = 86_400
    }

    static let illustrationAPI = makeAPI(
        name: "Illustration",
        schemaJSON: illustrationSchemaJSON,
        allowedChildren: ["ProgressRing"]
    )
    static let progressRingAPI = makeAPI(
        name: "ProgressRing",
        schemaJSON: progressRingSchemaJSON,
        allowedChildren: []
    )
    static let countdownAPI = makeAPI(
        name: "Countdown",
        schemaJSON: countdownSchemaJSON,
        allowedChildren: []
    )
    static let presetsAPI = makeAPI(
        name: "Presets",
        schemaJSON: presetsSchemaJSON,
        allowedChildren: []
    )
    static let conditionalAPI = makeAPI(
        name: "Conditional",
        schemaJSON: conditionalSchemaJSON,
        allowedChildren: ["Illustration", "ProgressRing", "Presets", "Conditional", "Text", "Divider", "Column", "Row"]
    )

    static let allAPIs: [AnyComponentAPI] = [
        illustrationAPI,
        progressRingAPI,
        countdownAPI,
        presetsAPI,
        conditionalAPI,
    ]

    static let whitelistCatalog: AnyCatalog = Catalog(
        id: catalogID,
        protocolVersion: .v10,
        components: allAPIs,
        functions: []
    ).eraseToAnyCatalog()

    private static func makeAPI(name: String, schemaJSON: String, allowedChildren: [String]) -> AnyComponentAPI {
        do {
            let schema = try Schema(instance: schemaJSON)
            return AnyComponentAPI(name: name, schema: schema, allowedChildren: allowedChildren)
        } catch {
            preconditionFailure("Invalid built-in schema for \(name): \(error)")
        }
    }

    // MARK: - Strict Parsing (from validated raw JSONValue)

    static func parseColor(_ raw: String?) -> UInt32? {
        guard let text = raw, text.utf8.count == 7, text.first == "#",
              text.dropFirst().allSatisfy(\.isHexDigit) else {
            return nil
        }
        return UInt32(text.dropFirst(), radix: 16)
    }

    static func parseIllustration(from raw: JSONValue, componentID: String) throws -> A2UIIllustration {
        guard let object = raw.objectValue,
              let label = object["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty, label.count <= Limits.maxLabelLength,
              let gradientJSON = object["gradient"]?.arrayValue,
              (2...4).contains(gradientJSON.count) else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }
        let gradient = try gradientJSON.map { item -> UInt32 in
            guard let rgb = parseColor(item.stringValue) else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            return rgb
        }
        let aspect = extractFiniteNumber(object["aspect"]) ?? 2.2
        guard aspect.isFinite, (1...3).contains(aspect) else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }

        let layersJSON = object["layers"]?.arrayValue ?? []
        guard layersJSON.count <= Limits.maxLayersPerIllustration else {
            throw A2UIValidationFailure.visualBudgetExceeded
        }
        let layers = try layersJSON.map { try parseLayer($0, componentID: componentID) }

        let childID: String?
        if let rawChild = object["child"] {
            guard let id = rawChild.stringValue, !id.isEmpty else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            childID = id
        } else {
            childID = nil
        }

        return A2UIIllustration(
            label: label,
            gradient: gradient,
            layers: layers,
            aspect: aspect,
            child: childID
        )
    }

    private static func parseLayer(_ json: JSONValue, componentID: String) throws -> A2UIIllustration.Layer {
        guard let object = json.objectValue else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }

        func parseCoords(_ raw: JSONValue?) throws -> [Double] {
            guard let array = raw?.arrayValue else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            guard array.count <= Limits.maxCoordinatesPerLayer else {
                throw A2UIValidationFailure.visualBudgetExceeded
            }
            return try array.map { item in
                guard let number = extractFiniteNumber(item), (0...1_000).contains(number) else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
                }
                return number
            }
        }

        if let circle = object["circle"] {
            guard object.count == 2,
                  let fill = parseColor(object["fill"]?.stringValue) else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            let values = try parseCoords(circle)
            guard values.count == 3, values[2] > 0 else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            return .circle(x: values[0], y: values[1], radius: values[2], fill: fill)
        }

        if let polygon = object["polygon"] {
            guard object.count == 2,
                  let fill = parseColor(object["fill"]?.stringValue) else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            let values = try parseCoords(polygon)
            guard values.count >= 6, values.count.isMultiple(of: 2) else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            return .polygon(values, fill: fill)
        }

        guard object.count == 3,
              let curve = object["curve"],
              let stroke = parseColor(object["stroke"]?.stringValue),
              let width = extractFiniteNumber(object["width"]),
              (1...32).contains(width) else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }
        let values = try parseCoords(curve)
        guard values.count >= 6, (values.count - 2).isMultiple(of: 4) else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }
        return .curve(values, stroke: stroke, width: width)
    }

    static func parseRing(from raw: JSONValue, componentID: String) throws -> A2UIProgressRing {
        guard let object = raw.objectValue,
              let label = object["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty, label.count <= Limits.maxRingLabelLength else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }
        let tint: UInt32
        if let rawTint = object["tint"]?.stringValue {
            guard let parsed = parseColor(rawTint) else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            tint = parsed
        } else {
            tint = 0x20574D
        }

        let source = object["source"]?.stringValue
        let value = extractFiniteNumber(object["value"])
        switch (source, value) {
        case (let id?, nil) where !id.isEmpty:
            return A2UIProgressRing(input: .field(id), label: label, tint: tint)
        case (nil, let fraction?) where (0...1).contains(fraction):
            return A2UIProgressRing(input: .fraction(fraction), label: label, tint: tint)
        default:
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }
    }

    @MainActor
    static func parsePresets(from raw: JSONValue, componentID: String, surface: SurfaceViewModel) throws -> A2UIPresets {
        guard let object = raw.objectValue,
              let target = object["target"]?.stringValue, !target.isEmpty,
              let valuesJSON = object["values"]?.arrayValue,
              (Limits.minPresets...Limits.maxPresets).contains(valuesJSON.count) else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }
        let values = try valuesJSON.map { item -> Double in
            guard let number = extractFiniteNumber(item), abs(number) <= 1_000_000 else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            return number
        }
        guard Set(values.map(A2UIFieldValue.formatNumber)).count == values.count else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }

        let label: String?
        if let rawLabel = object["label"] {
            if let text = rawLabel.stringValue {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= Limits.maxLabelLength else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
                }
                label = trimmed
            } else if let obj = rawLabel.objectValue, obj.count == 1, let path = obj["@path"]?.stringValue {
                guard let resolved = surface.dataModel.get(path)?.stringValue else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
                }
                let trimmed = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= Limits.maxLabelLength else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
                }
                label = trimmed
            } else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
        } else {
            label = nil
        }

        return A2UIPresets(target: target, values: values, label: label)
    }

    static func parseConditional(from raw: JSONValue, componentID: String) throws -> A2UIConditional {
        guard let object = raw.objectValue,
              let source = object["source"]?.stringValue, !source.isEmpty,
              let equals = object["equals"]?.stringValue, !equals.isEmpty,
              equals.count <= Limits.maxLabelLength,
              let child = object["child"]?.stringValue, !child.isEmpty else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
        }
        let otherwise: String?
        if let rawOtherwise = object["otherwise"] {
            guard let id = rawOtherwise.stringValue, !id.isEmpty else {
                throw A2UIValidationFailure.invalidVisualDefinition(componentID: componentID)
            }
            otherwise = id
        } else {
            otherwise = nil
        }
        return A2UIConditional(source: source, equals: equals, child: child, otherwise: otherwise)
    }

    static func acceptsPresetValue(_ number: Double, for kind: A2UIFieldControlKind) -> Bool {
        switch kind {
        case .slider(let minVal, let maxVal, let steps, _):
            guard number.isFinite, number >= minVal, number <= maxVal else { return false }
            guard let steps, steps > 0 else { return true }
            let stepSize = (maxVal - minVal) / Double(steps)
            guard stepSize > 0 else { return false }
            let index = (number - minVal) / stepSize
            return abs(index - index.rounded()) <= 1e-6
        case .countdown(let unit):
            return unit.accepts(number)
        case .singlePicker, .multiPicker:
            return false
        }
    }

    private static func extractFiniteNumber(_ value: JSONValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case .integer(let intVal): return Double(intVal)
        case .number(let doubleVal): return doubleVal.isFinite ? doubleVal : nil
        default: return nil
        }
    }

    // MARK: - Component Schemas (JSON Schema 2020-12)

    private static let sharedDefsJSON = """
    "$defs": {
      "ComponentId": {
        "type": "string",
        "pattern": "^[A-Za-z_][A-Za-z0-9_-]{0,63}$"
      },
      "TargetId": {
        "type": "string",
        "pattern": "^[A-Za-z_][A-Za-z0-9_-]{0,63}$"
      },
      "Label": {
        "type": "string",
        "minLength": 1,
        "maxLength": 96
      },
      "Coordinate": {
        "type": "number",
        "minimum": 0,
        "maximum": 1000
      },
      "Color": {
        "type": "string",
        "pattern": "^#[0-9A-Fa-f]{6}$"
      },
      "Path": {
        "type": "object",
        "properties": {
          "@path": {
            "type": "string",
            "maxLength": 256,
            "pattern": "^(?:/[a-zA-Z0-9_-]{1,64}){1,8}$"
          }
        },
        "required": ["@path"],
        "additionalProperties": false
      },
      "Layer": {
        "oneOf": [
          {
            "type": "object",
            "properties": {
              "circle": {
                "type": "array",
                "prefixItems": [
                  { "$ref": "#/$defs/Coordinate" },
                  { "$ref": "#/$defs/Coordinate" },
                  { "type": "number", "exclusiveMinimum": 0, "maximum": 1000 }
                ],
                "minItems": 3,
                "maxItems": 3
              },
              "fill": { "$ref": "#/$defs/Color" }
            },
            "required": ["circle", "fill"],
            "additionalProperties": false
          },
          {
            "type": "object",
            "properties": {
              "polygon": {
                "type": "array",
                "items": { "$ref": "#/$defs/Coordinate" },
                "minItems": 6,
                "maxItems": 128
              },
              "fill": { "$ref": "#/$defs/Color" }
            },
            "required": ["polygon", "fill"],
            "additionalProperties": false
          },
          {
            "type": "object",
            "properties": {
              "curve": {
                "type": "array",
                "items": { "$ref": "#/$defs/Coordinate" },
                "minItems": 6,
                "maxItems": 128
              },
              "stroke": { "$ref": "#/$defs/Color" },
              "width": { "type": "number", "minimum": 1, "maximum": 32 }
            },
            "required": ["curve", "stroke", "width"],
            "additionalProperties": false
          }
        ]
      }
    }
    """

    private static let illustrationSchemaJSON = """
    {
      "type": "object",
      "properties": {
        "id": { "$ref": "#/$defs/ComponentId" },
        "component": { "const": "Illustration" },
        "label": { "$ref": "#/$defs/Label" },
        "gradient": {
          "type": "array",
          "minItems": 2,
          "maxItems": 4,
          "items": { "$ref": "#/$defs/Color" }
        },
        "layers": {
          "type": "array",
          "maxItems": 32,
          "items": { "$ref": "#/$defs/Layer" }
        },
        "aspect": { "type": "number", "minimum": 1, "maximum": 3 },
        "child": { "$ref": "#/$defs/ComponentId" }
      },
      "required": ["id", "component", "label", "gradient"],
      "additionalProperties": false,
      \(sharedDefsJSON)
    }
    """

    private static let progressRingSchemaJSON = """
    {
      "type": "object",
      "properties": {
        "id": { "$ref": "#/$defs/ComponentId" },
        "component": { "const": "ProgressRing" },
        "label": { "type": "string", "minLength": 1, "maxLength": 32 },
        "tint": { "$ref": "#/$defs/Color" },
        "source": { "$ref": "#/$defs/TargetId" },
        "value": { "type": "number", "minimum": 0, "maximum": 1 }
      },
      "required": ["id", "component", "label"],
      "additionalProperties": false,
      "oneOf": [
        { "required": ["value"] },
        { "required": ["source"] }
      ],
      \(sharedDefsJSON)
    }
    """

    private static let countdownSchemaJSON = """
    {
      "type": "object",
      "properties": {
        "id": { "$ref": "#/$defs/ComponentId" },
        "component": { "const": "Countdown" },
        "label": { "$ref": "#/$defs/Label" },
        "unit": { "enum": ["seconds", "minutes"] },
        "value": { "$ref": "#/$defs/Path" }
      },
      "required": ["id", "component", "label", "unit", "value"],
      "additionalProperties": false,
      \(sharedDefsJSON)
    }
    """

    private static let presetsSchemaJSON = """
    {
      "type": "object",
      "properties": {
        "id": { "$ref": "#/$defs/ComponentId" },
        "component": { "const": "Presets" },
        "target": { "$ref": "#/$defs/TargetId" },
        "label": {
          "oneOf": [
            { "$ref": "#/$defs/Label" },
            { "$ref": "#/$defs/Path" }
          ]
        },
        "values": {
          "type": "array",
          "minItems": 2,
          "maxItems": 6,
          "uniqueItems": true,
          "items": { "type": "number", "minimum": -1000000, "maximum": 1000000 }
        }
      },
      "required": ["id", "component", "target", "values"],
      "additionalProperties": false,
      \(sharedDefsJSON)
    }
    """

    private static let conditionalSchemaJSON = """
    {
      "type": "object",
      "properties": {
        "id": { "$ref": "#/$defs/ComponentId" },
        "component": { "const": "Conditional" },
        "source": { "$ref": "#/$defs/TargetId" },
        "equals": { "$ref": "#/$defs/Label" },
        "child": { "$ref": "#/$defs/ComponentId" },
        "otherwise": { "$ref": "#/$defs/ComponentId" }
      },
      "required": ["id", "component", "source", "equals", "child"],
      "additionalProperties": false,
      \(sharedDefsJSON)
    }
    """
}
