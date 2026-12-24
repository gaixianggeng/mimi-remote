import A2UICore
import BasicCatalog
import CryptoKit
import Foundation
import OrderedJSON

/// 单张 A2UI 卡片的隔离作用域。绝不能仅用 `surfaceId` 作为键，
/// 避免不同 Host、会话、消息或同消息内多个区块复用相同 `surfaceId` 时发生串态。
struct A2UICardScope: Hashable, Sendable {
    let hostScope: HostScope
    let sessionID: SessionID
    let messageID: String
    let blockOrdinal: Int
}

/// P0.2 官方 A2UI 表单的硬性安全与体量预算。
enum A2UIFormLimits {
    static let maxPayloadBytes = 128 * 1024
    static let maxLineBytes = 64 * 1024
    static let minLineCount = 1
    static let maxLineCount = 32
    static let maxComponents = 64
    static let maxNestingDepth = 8
    static let maxEditableInputs = 12
    static let maxVisibleTextBytes = 16 * 1024
    static let maxSliderSteps = 10_000

    static let allowedComponents: Set<String> = [
        "Column",
        "Row",
        "Text",
        "Divider",
        "ChoicePicker",
        "Slider",
    ]

    static let allowedMessageKeys: Set<String> = [
        "createSurface",
        "updateComponents",
        "updateDataModel",
    ]

    static let allowedTextVariants: Set<String> = [
        "body",
        "caption",
    ]
}

/// 严格校验失败原因（按安全边界归类，便于单测精确断言与 UI 降级提示）。
enum A2UIValidationFailure: Error, Equatable, LocalizedError {
    case emptyPayload
    case payloadTooLarge(actualBytes: Int, limitBytes: Int)
    case invalidUTF8
    case invalidLineCount(actual: Int, min: Int, max: Int)
    case lineTooLarge(lineNumber: Int, actualBytes: Int, limitBytes: Int)
    case malformedJSON(lineNumber: Int)
    case unsupportedVersion(lineNumber: Int, version: String?)
    case unsupportedMessageType(lineNumber: Int)
    case sendDataModelNotAllowed
    case unsupportedCatalogID(String)
    case multipleSurfacesNotAllowed
    case missingCreateSurface
    case disallowedComponent(String)
    case disallowedTextVariant(String)
    case functionCallNotAllowed
    case actionOrChecksNotAllowed
    case dynamicChildTemplateNotAllowed
    case componentLimitExceeded(actual: Int, limit: Int)
    case nestingDepthExceeded(actual: Int, limit: Int)
    case editableInputLimitExceeded(actual: Int, limit: Int)
    case visibleTextBudgetExceeded(actualBytes: Int, limitBytes: Int)
    case literalInputValueNotAllowed(componentID: String)
    case invalidBindingPath(componentID: String, path: String)
    case duplicateBindingPath(String)
    case emptyOrDuplicateFieldLabel(componentID: String)
    case invalidChoicePickerOptions(componentID: String)
    case invalidChoicePickerInitialValue(componentID: String)
    case invalidSliderRangeOrSteps(componentID: String)
    case invalidSliderInitialValue(componentID: String)
    case unreferencedComponent(String)
    case cyclicOrUnresolvedNode(String)
    case visualBudgetExceeded
    case invalidVisualDefinition(componentID: String)
    case hiddenEditableInput(componentID: String)
    case invalidVisualReference(componentID: String)
    case sdkValidationFailed(String)

    var errorDescription: String? {
        L10n.text("ui.a2ui_fallback_detail")
    }

    /// 仅内容畸形、不支持或超出结构预算的校验失败提供「改用离线网页重做」；
    /// 超大载荷仍保留错误提示与重试路径，避免把体量超限误导为格式不兼容。
    var canRedoAsHTML: Bool {
        switch self {
        case .payloadTooLarge, .lineTooLarge:
            return false
        default:
            return true
        }
    }
}

struct A2UIOptionDescriptor: Equatable, Sendable {
    let value: String
    let label: String
}

enum A2UIFieldControlKind: Equatable, Sendable {
    case singlePicker(options: [A2UIOptionDescriptor])
    case multiPicker(options: [A2UIOptionDescriptor])
    case slider(min: Double, max: Double, steps: Int?, unit: String?)
    case countdown(unit: A2UIIntervalUnit)

    var optionLabelByValue: [String: String] {
        switch self {
        case .singlePicker(let options), .multiPicker(let options):
            return Dictionary(uniqueKeysWithValues: options.map { ($0.value, $0.label) })
        case .slider, .countdown:
            return [:]
        }
    }

    var orderedOptions: [A2UIOptionDescriptor] {
        switch self {
        case .singlePicker(let options), .multiPicker(let options):
            return options
        case .slider, .countdown:
            return []
        }
    }
}

enum A2UIFieldValue: Equatable, Sendable {
    case single(String)
    case multi([String])
    case number(Double)

    /// 语义相等判定：多选顺序不影响语义相等，滑块采用有限浮点容差比较。
    static func semanticallyEqual(_ lhs: A2UIFieldValue, _ rhs: A2UIFieldValue) -> Bool {
        switch (lhs, rhs) {
        case (.single(let a), .single(let b)):
            return a == b
        case (.multi(let a), .multi(let b)):
            return Set(a) == Set(b)
        case (.number(let a), .number(let b)):
            return abs(a - b) <= 1e-9
        default:
            return false
        }
    }

    /// 供文本摘要、冲突提示和滑块标签使用的可读格式。
    func formattedText(for kind: A2UIFieldControlKind, emptySelectionLabel: String) -> String {
        switch (self, kind) {
        case (.single(let value), .singlePicker(let options)):
            return options.first { $0.value == value }?.label ?? value
        case (.multi(let values), .multiPicker(let options)):
            let selected = Set(values)
            let orderedLabels = options
                .filter { selected.contains($0.value) }
                .map(\.label)
            if orderedLabels.isEmpty {
                return emptySelectionLabel
            }
            return orderedLabels.joined(separator: ", ")
        case (.number(let number), .slider(_, _, _, let unit)):
            let formatted = Self.formatNumber(number)
            guard let unit, !unit.isEmpty else { return formatted }
            if unit == "%" {
                return "\(formatted)%"
            }
            return "\(formatted) \(unit)"
        case (.number(let number), .countdown(let unit)):
            return unit.display(number)
        case (.single(let value), _):
            return value
        case (.multi(let values), _):
            return values.isEmpty ? emptySelectionLabel : values.joined(separator: ", ")
        case (.number(let number), _):
            return Self.formatNumber(number)
        }
    }

    static func formatNumber(_ number: Double) -> String {
        if let whole = Int(exactly: number) {
            return String(whole)
        }
        let rounded = (number * 1_000_000).rounded() / 1_000_000
        guard rounded.isFinite, rounded != 0 else { return String(number) }
        if let whole = Int(exactly: rounded) {
            return String(whole)
        }
        return String(format: "%g", rounded)
    }

    /// 转换为写回官方 `A2UICore.DataModel` 所需的 `JSONValue`。
    func toJSONValue() -> JSONValue {
        switch self {
        case .single(let value):
            return .array([.string(value)])
        case .multi(let values):
            return .array(values.map(JSONValue.string))
        case .number(let number):
            if let whole = Int(exactly: number) {
                return .integer(whole)
            }
            return .number(number)
        }
    }
}

struct A2UIFieldDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let path: String
    let label: String
    let kind: A2UIFieldControlKind
    let defaultValue: A2UIFieldValue
}

/// 经临时严格 `MessageProcessor` 完整验证后才可发布的不可变文档快照。
struct A2UIValidatedDocument: Sendable {
    let contentVersion: String
    let surfaceID: String
    let rawBytes: Data
    let parsedLines: [JSONValue]
    let fields: [A2UIFieldDescriptor]
    let visibleTextByteCount: Int
    let componentCount: Int
    let maxDepth: Int
    let visuals: A2UIVisualDocumentData

    init(
        contentVersion: String,
        surfaceID: String,
        rawBytes: Data,
        parsedLines: [JSONValue],
        fields: [A2UIFieldDescriptor],
        visibleTextByteCount: Int,
        componentCount: Int,
        maxDepth: Int,
        visuals: A2UIVisualDocumentData = .empty
    ) {
        self.contentVersion = contentVersion
        self.surfaceID = surfaceID
        self.rawBytes = rawBytes
        self.parsedLines = parsedLines
        self.fields = fields
        self.visibleTextByteCount = visibleTextByteCount
        self.componentCount = componentCount
        self.maxDepth = maxDepth
        self.visuals = visuals
    }

    var fieldByID: [String: A2UIFieldDescriptor] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0) })
    }

    var defaultValuesByID: [String: A2UIFieldValue] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0.defaultValue) })
    }
}

/// 在隔离临时 `MessageProcessor`（strict 模式、6 控件白名单、空函数集）内执行原子校验。
/// 任一行或任一后置语义检查失败均抛错，绝不发布半成品或降级渲染局部状态。
enum A2UIFormValidator {
    static let whitelistCatalog: AnyCatalog = Catalog(
        id: V10BasicCatalog.catalogURI,
        protocolVersion: .v10,
        components: [
            V10BasicCatalogComponents.column,
            V10BasicCatalogComponents.row,
            V10BasicCatalogComponents.text,
            V10BasicCatalogComponents.divider,
            V10BasicCatalogComponents.choicePicker,
            V10BasicCatalogComponents.slider,
        ],
        functions: []
    ).eraseToAnyCatalog()

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    static func validate(jsonl: String) throws -> A2UIValidatedDocument {
        try validate(data: Data(jsonl.utf8))
    }

    @MainActor
    static func validate(data: Data) throws -> A2UIValidatedDocument {
        guard !data.isEmpty else {
            throw A2UIValidationFailure.emptyPayload
        }
        guard data.count <= A2UIFormLimits.maxPayloadBytes else {
            throw A2UIValidationFailure.payloadTooLarge(
                actualBytes: data.count,
                limitBytes: A2UIFormLimits.maxPayloadBytes
            )
        }
        guard let rawText = String(bytes: data, encoding: .utf8) else {
            throw A2UIValidationFailure.invalidUTF8
        }

        let rawLines = rawText.split(whereSeparator: \.isNewline)
        var nonEmptyLines: [(number: Int, text: String)] = []
        for (offset, segment) in rawLines.enumerated() {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let lineNumber = offset + 1
            let byteCount = segment.utf8.count
            guard byteCount <= A2UIFormLimits.maxLineBytes else {
                throw A2UIValidationFailure.lineTooLarge(
                    lineNumber: lineNumber,
                    actualBytes: byteCount,
                    limitBytes: A2UIFormLimits.maxLineBytes
                )
            }
            nonEmptyLines.append((lineNumber, String(segment)))
        }

        guard nonEmptyLines.count >= A2UIFormLimits.minLineCount,
              nonEmptyLines.count <= A2UIFormLimits.maxLineCount else {
            throw A2UIValidationFailure.invalidLineCount(
                actual: nonEmptyLines.count,
                min: A2UIFormLimits.minLineCount,
                max: A2UIFormLimits.maxLineCount
            )
        }

        var parsedLines: [JSONValue] = []
        var expectedSurfaceID: String?
        var sawCreateSurface = false
        var rawBindingsByComponentID: [String: String] = [:]
        var rawVisualComponentsByID: [String: JSONValue] = [:]

        for entry in nonEmptyLines {
            let payload: JSONValue
            do {
                payload = try JSONValue.parse(entry.text)
            } catch {
                throw A2UIValidationFailure.malformedJSON(lineNumber: entry.number)
            }
            guard let object = payload.objectValue else {
                throw A2UIValidationFailure.malformedJSON(lineNumber: entry.number)
            }
            guard let version = object["version"]?.stringValue, version == "1.0" else {
                throw A2UIValidationFailure.unsupportedVersion(
                    lineNumber: entry.number,
                    version: object["version"]?.stringValue
                )
            }

            let operationKeys = object.keys.filter { $0 != "version" }
            guard operationKeys.count == 1,
                  let opKey = operationKeys.first,
                  A2UIFormLimits.allowedMessageKeys.contains(opKey),
                  let opBody = object[opKey]?.objectValue else {
                throw A2UIValidationFailure.unsupportedMessageType(lineNumber: entry.number)
            }

            guard let surfaceID = opBody["surfaceId"]?.stringValue,
                  !surfaceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw A2UIValidationFailure.malformedJSON(lineNumber: entry.number)
            }

            if let existing = expectedSurfaceID {
                guard existing == surfaceID else {
                    throw A2UIValidationFailure.multipleSurfacesNotAllowed
                }
            } else {
                expectedSurfaceID = surfaceID
            }

            if opKey == "createSurface" {
                guard !sawCreateSurface else {
                    throw A2UIValidationFailure.multipleSurfacesNotAllowed
                }
                sawCreateSurface = true
                if opBody["sendDataModel"]?.boolValue == true {
                    throw A2UIValidationFailure.sendDataModelNotAllowed
                }
                if let catalogID = opBody["catalogId"]?.stringValue,
                   catalogID != V10BasicCatalog.catalogURI {
                    throw A2UIValidationFailure.unsupportedCatalogID(catalogID)
                }
                if let components = opBody["components"]?.arrayValue {
                    try preValidateRawComponents(
                        components,
                        bindingsByComponentID: &rawBindingsByComponentID,
                        visualComponentsByID: &rawVisualComponentsByID
                    )
                }
            } else if opKey == "updateComponents" {
                guard sawCreateSurface else {
                    throw A2UIValidationFailure.missingCreateSurface
                }
                if let components = opBody["components"]?.arrayValue {
                    try preValidateRawComponents(
                        components,
                        bindingsByComponentID: &rawBindingsByComponentID,
                        visualComponentsByID: &rawVisualComponentsByID
                    )
                }
            } else if opKey == "updateDataModel" {
                guard sawCreateSurface else {
                    throw A2UIValidationFailure.missingCreateSurface
                }
            }

            parsedLines.append(payload)
        }

        guard sawCreateSurface, let surfaceID = expectedSurfaceID else {
            throw A2UIValidationFailure.missingCreateSurface
        }

        // 在完全隔离的临时 MessageProcessor（strict 模式）中回放每一行，
        // 利用官方 A2UICore 做 JSON Schema 2020-12 与组件图拓扑校验。
        let isolatedProcessor = MessageProcessor(
            catalogs: [whitelistCatalog, A2UIVisualSchema.whitelistCatalog],
            validationConfig: .strict
        )
        for linePayload in parsedLines {
            do {
                try isolatedProcessor.processMessages(linePayload)
            } catch {
                throw A2UIValidationFailure.sdkValidationFailed(error.localizedDescription)
            }
        }

        guard isolatedProcessor.surfaceGroupModel.surfacesMap.count == 1,
              let surface = isolatedProcessor.surfaceGroupModel[surfaceID],
              surface.protocolVersion == .v10,
              !surface.sendDataModel,
              let rootNode = surface.rootNode else {
            throw A2UIValidationFailure.sdkValidationFailed("Surface failed post-validation.")
        }

        let inspection = try inspectResolvedTree(
            rootNode: rootNode,
            surface: surface,
            rawBindingsByComponentID: rawBindingsByComponentID,
            rawVisualComponentsByID: rawVisualComponentsByID
        )

        return A2UIValidatedDocument(
            contentVersion: sha256Hex(of: data),
            surfaceID: surfaceID,
            rawBytes: data,
            parsedLines: parsedLines,
            fields: inspection.fields,
            visibleTextByteCount: inspection.visibleTextBytes,
            componentCount: inspection.componentCount,
            maxDepth: inspection.maxDepth,
            visuals: inspection.visuals
        )
    }

    /// 基于已校验的 `A2UIValidatedDocument` 实例化一张卡片专属的官方 `MessageProcessor` 与 `SurfaceViewModel`。
    @MainActor
    static func instantiateLiveSurface(
        from document: A2UIValidatedDocument
    ) throws -> (processor: MessageProcessor, surface: SurfaceViewModel) {
        let processor = MessageProcessor(
            catalogs: [whitelistCatalog, A2UIVisualSchema.whitelistCatalog],
            validationConfig: .strict
        )
        for linePayload in document.parsedLines {
            try processor.processMessages(linePayload)
        }
        guard let surface = processor.surfaceGroupModel[document.surfaceID] else {
            throw A2UIValidationFailure.sdkValidationFailed("Instantiated surface missing.")
        }
        return (processor, surface)
    }
}

private extension A2UIFormValidator {
    struct TreeInspection {
        let fields: [A2UIFieldDescriptor]
        let visibleTextBytes: Int
        let componentCount: Int
        let maxDepth: Int
        let visuals: A2UIVisualDocumentData
    }

    static func preValidateRawComponents(
        _ components: [JSONValue],
        bindingsByComponentID: inout [String: String],
        visualComponentsByID: inout [String: JSONValue]
    ) throws {
        for rawComponent in components {
            guard let comp = rawComponent.objectValue,
                  let id = comp["id"]?.stringValue,
                  let kind = comp["component"]?.stringValue else {
                continue
            }

            let isBasic = A2UIFormLimits.allowedComponents.contains(kind)
            let isVisual = A2UIVisualSchema.allowedComponents.contains(kind)
            guard isBasic || isVisual else {
                throw A2UIValidationFailure.disallowedComponent(kind)
            }

            if isVisual {
                guard comp["@catalogId"]?.stringValue == A2UIVisualSchema.catalogID else {
                    throw A2UIValidationFailure.unsupportedCatalogID(comp["@catalogId"]?.stringValue ?? "")
                }
                visualComponentsByID[id] = rawComponent
            } else {
                if let overrideCatalog = comp["@catalogId"]?.stringValue,
                   overrideCatalog != V10BasicCatalog.catalogURI {
                    throw A2UIValidationFailure.unsupportedCatalogID(overrideCatalog)
                }
                visualComponentsByID.removeValue(forKey: id)
            }

            try rejectDisallowedExpressions(in: rawComponent)

            switch kind {
            case "Text":
                if let variant = comp["variant"]?.stringValue,
                   !A2UIFormLimits.allowedTextVariants.contains(variant) {
                    throw A2UIValidationFailure.disallowedTextVariant(variant)
                }

            case "Column", "Row":
                // P0 仅允许静态子组件 ID 数组，禁止模板循环生成不可预测的控件树。
                if let children = comp["children"], children.arrayValue == nil {
                    throw A2UIValidationFailure.dynamicChildTemplateNotAllowed
                }

            case "ChoicePicker", "Slider", "Countdown":
                guard let valueObj = comp["value"]?.objectValue,
                      valueObj.count == 1,
                      let path = valueObj["@path"]?.stringValue else {
                    throw A2UIValidationFailure.literalInputValueNotAllowed(componentID: id)
                }
                guard isValidAbsolutePointer(path) else {
                    throw A2UIValidationFailure.invalidBindingPath(componentID: id, path: path)
                }
                bindingsByComponentID[id] = path

                if kind == "Slider" {
                    let minVal = extractFiniteNumber(comp["min"]) ?? 0
                    guard let maxVal = extractFiniteNumber(comp["max"]),
                          maxVal > minVal else {
                        throw A2UIValidationFailure.invalidSliderRangeOrSteps(componentID: id)
                    }
                    if let stepsRaw = comp["steps"] {
                        guard case .integer(let steps) = stepsRaw,
                              steps >= 1,
                              steps <= A2UIFormLimits.maxSliderSteps else {
                            throw A2UIValidationFailure.invalidSliderRangeOrSteps(componentID: id)
                        }
                    }
                }

            case "Presets":
                if let rawLabel = comp["label"], let obj = rawLabel.objectValue {
                    guard obj.count == 1, let path = obj["@path"]?.stringValue else {
                        throw A2UIValidationFailure.invalidVisualDefinition(componentID: id)
                    }
                    guard isValidAbsolutePointer(path) else {
                        throw A2UIValidationFailure.invalidBindingPath(componentID: id, path: path)
                    }
                }

            default:
                break
            }
        }
    }

    static func rejectDisallowedExpressions(in value: JSONValue) throws {
        switch value {
        case .object(let dict):
            for (key, nested) in dict {
                if key == "@call" || key == "call" {
                    throw A2UIValidationFailure.functionCallNotAllowed
                }
                if key == "@checks" || key == "checks" || key == "action" || key == "event" || key == "functionCall" {
                    throw A2UIValidationFailure.actionOrChecksNotAllowed
                }
                try rejectDisallowedExpressions(in: nested)
            }
        case .array(let elements):
            for element in elements {
                try rejectDisallowedExpressions(in: element)
            }
        default:
            break
        }
    }

    static func isValidAbsolutePointer(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count > 1 else { return false }
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                return false
            }
        }
        return true
    }

    static func extractFiniteNumber(_ value: JSONValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case .integer(let intVal):
            return Double(intVal)
        case .number(let doubleVal):
            return doubleVal.isFinite ? doubleVal : nil
        default:
            return nil
        }
    }

    @MainActor
    static func inspectResolvedTree(
        rootNode: Node,
        surface: SurfaceViewModel,
        rawBindingsByComponentID: [String: String],
        rawVisualComponentsByID: [String: JSONValue]
    ) throws -> TreeInspection {
        var visitedIDs: Set<String> = []
        var activeStack: Set<String> = []
        var fields: [A2UIFieldDescriptor] = []
        var usedPaths: Set<String> = []
        var usedLabels: Set<String> = []
        var visibleTextBytes = 0
        var maxDepth = 0
        var illustrations: [String: A2UIIllustration] = [:]
        var rings: [String: A2UIProgressRing] = [:]
        var presetsByID: [String: A2UIPresets] = [:]
        var conditionals: [String: A2UIConditional] = [:]
        var drawingPoints = 0
        var countdownCount = 0

        func addVisibleText(_ text: String) throws {
            visibleTextBytes += text.utf8.count
            guard visibleTextBytes <= A2UIFormLimits.maxVisibleTextBytes else {
                throw A2UIValidationFailure.visibleTextBudgetExceeded(
                    actualBytes: visibleTextBytes,
                    limitBytes: A2UIFormLimits.maxVisibleTextBytes
                )
            }
        }

        func walk(_ node: Node, depth: Int, insideConditional: Bool) throws {
            guard node.state == .resolved else {
                throw A2UIValidationFailure.cyclicOrUnresolvedNode(node.id)
            }
            guard !activeStack.contains(node.id) else {
                throw A2UIValidationFailure.cyclicOrUnresolvedNode(node.id)
            }
            // 防止共享子节点 DAG 绕过树深度/控件去重边界。
            guard !visitedIDs.contains(node.id) else {
                throw A2UIValidationFailure.cyclicOrUnresolvedNode(node.id)
            }
            guard depth <= A2UIFormLimits.maxNestingDepth else {
                throw A2UIValidationFailure.nestingDepthExceeded(
                    actual: depth,
                    limit: A2UIFormLimits.maxNestingDepth
                )
            }
            maxDepth = max(maxDepth, depth)
            visitedIDs.insert(node.id)
            guard visitedIDs.count <= A2UIFormLimits.maxComponents else {
                throw A2UIValidationFailure.componentLimitExceeded(
                    actual: visitedIDs.count,
                    limit: A2UIFormLimits.maxComponents
                )
            }

            let isBasic = A2UIFormLimits.allowedComponents.contains(node.type)
            let isVisual = A2UIVisualSchema.allowedComponents.contains(node.type)
            guard isBasic || isVisual else {
                throw A2UIValidationFailure.disallowedComponent(node.type)
            }

            activeStack.insert(node.id)
            defer { activeStack.remove(node.id) }

            switch node.type {
            case "Text":
                if let text = node.string(for: "text") {
                    try addVisibleText(text)
                }

            case "Column", "Row":
                for child in node.children(for: "children") {
                    try walk(child, depth: depth + 1, insideConditional: insideConditional)
                }

            case "Divider":
                break

            case "ChoicePicker":
                guard !insideConditional else {
                    throw A2UIValidationFailure.hiddenEditableInput(componentID: node.id)
                }
                let field = try extractChoicePickerField(
                    node: node,
                    surface: surface,
                    rawBindingsByComponentID: rawBindingsByComponentID,
                    usedPaths: &usedPaths,
                    usedLabels: &usedLabels,
                    addVisibleText: addVisibleText
                )
                fields.append(field)
                guard fields.count <= A2UIFormLimits.maxEditableInputs else {
                    throw A2UIValidationFailure.editableInputLimitExceeded(
                        actual: fields.count,
                        limit: A2UIFormLimits.maxEditableInputs
                    )
                }

            case "Slider":
                guard !insideConditional else {
                    throw A2UIValidationFailure.hiddenEditableInput(componentID: node.id)
                }
                let field = try extractSliderField(
                    node: node,
                    surface: surface,
                    rawBindingsByComponentID: rawBindingsByComponentID,
                    usedPaths: &usedPaths,
                    usedLabels: &usedLabels,
                    addVisibleText: addVisibleText
                )
                fields.append(field)
                guard fields.count <= A2UIFormLimits.maxEditableInputs else {
                    throw A2UIValidationFailure.editableInputLimitExceeded(
                        actual: fields.count,
                        limit: A2UIFormLimits.maxEditableInputs
                    )
                }

            case "Countdown":
                guard !insideConditional else {
                    throw A2UIValidationFailure.hiddenEditableInput(componentID: node.id)
                }
                countdownCount += 1
                guard countdownCount <= A2UIVisualSchema.Limits.maxCountdowns else {
                    throw A2UIValidationFailure.visualBudgetExceeded
                }
                guard let raw = rawVisualComponentsByID[node.id] else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: node.id)
                }
                let field = try extractCountdownField(
                    node: node,
                    raw: raw,
                    surface: surface,
                    rawBindingsByComponentID: rawBindingsByComponentID,
                    usedPaths: &usedPaths,
                    usedLabels: &usedLabels,
                    addVisibleText: addVisibleText
                )
                fields.append(field)
                guard fields.count <= A2UIFormLimits.maxEditableInputs else {
                    throw A2UIValidationFailure.editableInputLimitExceeded(
                        actual: fields.count,
                        limit: A2UIFormLimits.maxEditableInputs
                    )
                }

            case "Illustration":
                guard let raw = rawVisualComponentsByID[node.id] else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: node.id)
                }
                let image = try A2UIVisualSchema.parseIllustration(from: raw, componentID: node.id)
                try addVisibleText(image.label)
                illustrations[node.id] = image
                drawingPoints += image.layers.reduce(0) { $0 + $1.pointCount }
                guard illustrations.count <= A2UIVisualSchema.Limits.maxIllustrations,
                      drawingPoints <= A2UIVisualSchema.Limits.maxPointsPerTree else {
                    throw A2UIValidationFailure.visualBudgetExceeded
                }
                if let childNode = node.child(for: "child") {
                    guard childNode.type == "ProgressRing" else {
                        throw A2UIValidationFailure.invalidVisualReference(componentID: node.id)
                    }
                    try walk(childNode, depth: depth + 1, insideConditional: insideConditional)
                } else if image.child != nil {
                    throw A2UIValidationFailure.cyclicOrUnresolvedNode(node.id)
                }

            case "ProgressRing":
                guard let raw = rawVisualComponentsByID[node.id] else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: node.id)
                }
                let ring = try A2UIVisualSchema.parseRing(from: raw, componentID: node.id)
                try addVisibleText(ring.label)
                rings[node.id] = ring
                guard rings.count <= A2UIVisualSchema.Limits.maxRings else {
                    throw A2UIValidationFailure.visualBudgetExceeded
                }

            case "Presets":
                guard let raw = rawVisualComponentsByID[node.id] else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: node.id)
                }
                let presets = try A2UIVisualSchema.parsePresets(from: raw, componentID: node.id, surface: surface)
                if let label = presets.label {
                    try addVisibleText(label)
                }
                presetsByID[node.id] = presets

            case "Conditional":
                guard let raw = rawVisualComponentsByID[node.id] else {
                    throw A2UIValidationFailure.invalidVisualDefinition(componentID: node.id)
                }
                let branch = try A2UIVisualSchema.parseConditional(from: raw, componentID: node.id)
                conditionals[node.id] = branch
                guard let childNode = node.child(for: "child") else {
                    throw A2UIValidationFailure.cyclicOrUnresolvedNode(node.id)
                }
                try walk(childNode, depth: depth + 1, insideConditional: true)
                if let otherwiseNode = node.child(for: "otherwise") {
                    try walk(otherwiseNode, depth: depth + 1, insideConditional: true)
                } else if branch.otherwise != nil {
                    throw A2UIValidationFailure.cyclicOrUnresolvedNode(node.id)
                }

            default:
                throw A2UIValidationFailure.disallowedComponent(node.type)
            }
        }

        guard surface.componentsModel.components.count <= A2UIFormLimits.maxComponents else {
            throw A2UIValidationFailure.componentLimitExceeded(
                actual: surface.componentsModel.components.count,
                limit: A2UIFormLimits.maxComponents
            )
        }

        try walk(rootNode, depth: 1, insideConditional: false)

        // 确认模型中的所有组件都被根树引用，拒绝孤立组件。
        for componentID in surface.componentsModel.components.keys.sorted() {
            if !visitedIDs.contains(componentID) {
                throw A2UIValidationFailure.unreferencedComponent(componentID)
            }
        }

        let fieldByID = Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0) })
        for (id, ring) in rings {
            if case .field(let targetID) = ring.input {
                guard let target = fieldByID[targetID], A2UIProgressRing.accepts(target.kind) else {
                    throw A2UIValidationFailure.invalidVisualReference(componentID: id)
                }
            }
        }
        for (id, presets) in presetsByID {
            guard let target = fieldByID[presets.target],
                  presets.values.allSatisfy({ A2UIVisualSchema.acceptsPresetValue($0, for: target.kind) }) else {
                throw A2UIValidationFailure.invalidVisualReference(componentID: id)
            }
        }
        for (id, branch) in conditionals {
            guard let target = fieldByID[branch.source],
                  case .singlePicker(let options) = target.kind,
                  options.contains(where: { $0.value == branch.equals }) else {
                throw A2UIValidationFailure.invalidVisualReference(componentID: id)
            }
        }

        let coverTint: UInt32? = {
            guard let first = rootNode.children(for: "children").first,
                  let image = illustrations[first.id],
                  let ringID = image.child else {
                return nil
            }
            return rings[ringID]?.tint
        }()

        let visuals = A2UIVisualDocumentData(
            illustrations: illustrations,
            rings: rings,
            presets: presetsByID,
            conditionals: conditionals,
            coverTint: coverTint
        )

        return TreeInspection(
            fields: fields,
            visibleTextBytes: visibleTextBytes,
            componentCount: visitedIDs.count,
            maxDepth: maxDepth,
            visuals: visuals
        )
    }

    @MainActor
    static func extractCountdownField(
        node: Node,
        raw: JSONValue,
        surface: SurfaceViewModel,
        rawBindingsByComponentID: [String: String],
        usedPaths: inout Set<String>,
        usedLabels: inout Set<String>,
        addVisibleText: (String) throws -> Void
    ) throws -> A2UIFieldDescriptor {
        guard let path = rawBindingsByComponentID[node.id],
              let object = raw.objectValue,
              let unitName = object["unit"]?.stringValue,
              let unit = A2UIIntervalUnit(rawValue: unitName) else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: node.id)
        }
        guard usedPaths.insert(path).inserted else {
            throw A2UIValidationFailure.duplicateBindingPath(path)
        }
        let label = (object["label"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLabel = label.lowercased()
        guard !label.isEmpty, usedLabels.insert(normalizedLabel).inserted else {
            throw A2UIValidationFailure.emptyOrDuplicateFieldLabel(componentID: node.id)
        }
        try addVisibleText(label)

        guard let rawModelValue = surface.dataModel.get(path),
              let initialNumber = extractFiniteNumber(rawModelValue),
              unit.accepts(initialNumber) else {
            throw A2UIValidationFailure.invalidVisualDefinition(componentID: node.id)
        }
        return A2UIFieldDescriptor(
            id: node.id,
            path: path,
            label: label,
            kind: .countdown(unit: unit),
            defaultValue: .number(initialNumber)
        )
    }

    @MainActor
    static func extractChoicePickerField(
        node: Node,
        surface: SurfaceViewModel,
        rawBindingsByComponentID: [String: String],
        usedPaths: inout Set<String>,
        usedLabels: inout Set<String>,
        addVisibleText: (String) throws -> Void
    ) throws -> A2UIFieldDescriptor {
        guard let path = rawBindingsByComponentID[node.id],
              let binding = node.dataBinding(for: "value") as DataBinding<[String]>?,
              case .path(let resolvedPath) = binding.identity,
              resolvedPath == path else {
            throw A2UIValidationFailure.literalInputValueNotAllowed(componentID: node.id)
        }
        guard usedPaths.insert(path).inserted else {
            throw A2UIValidationFailure.duplicateBindingPath(path)
        }

        let label = (node.string(for: "label") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLabel = label.lowercased()
        guard !label.isEmpty, usedLabels.insert(normalizedLabel).inserted else {
            throw A2UIValidationFailure.emptyOrDuplicateFieldLabel(componentID: node.id)
        }
        try addVisibleText(label)

        let options = try extractOptions(from: node)
        guard !options.isEmpty else {
            throw A2UIValidationFailure.invalidChoicePickerOptions(componentID: node.id)
        }
        for option in options {
            try addVisibleText(option.label)
        }
        let allowedValues = Set(options.map(\.value))

        // 严格检查 dataModel 中的原始类型，拒绝字符串/数字/缺失或越界初始值。
        guard let rawModelValue = surface.dataModel.get(path),
              case .array(let rawElements) = rawModelValue else {
            throw A2UIValidationFailure.invalidChoicePickerInitialValue(componentID: node.id)
        }
        var initialSelections: [String] = []
        var seenSelections: Set<String> = []
        for element in rawElements {
            guard case .string(let selected) = element,
                  allowedValues.contains(selected),
                  seenSelections.insert(selected).inserted else {
                throw A2UIValidationFailure.invalidChoicePickerInitialValue(componentID: node.id)
            }
            initialSelections.append(selected)
        }

        let variant = node.string(for: "variant") ?? "mutuallyExclusive"
        switch variant {
        case "mutuallyExclusive":
            guard initialSelections.count == 1, let single = initialSelections.first else {
                throw A2UIValidationFailure.invalidChoicePickerInitialValue(componentID: node.id)
            }
            return A2UIFieldDescriptor(
                id: node.id,
                path: path,
                label: label,
                kind: .singlePicker(options: options),
                defaultValue: .single(single)
            )

        case "multipleSelection":
            return A2UIFieldDescriptor(
                id: node.id,
                path: path,
                label: label,
                kind: .multiPicker(options: options),
                defaultValue: .multi(initialSelections)
            )

        default:
            throw A2UIValidationFailure.sdkValidationFailed("Unsupported ChoicePicker variant: \(variant)")
        }
    }

    @MainActor
    static func extractOptions(from node: Node) throws -> [A2UIOptionDescriptor] {
        var options: [A2UIOptionDescriptor] = []
        var seenValues: Set<String> = []

        if let resolvedArray = node.array(for: "options") {
            for element in resolvedArray {
                guard let dict = element as? ResolvedDictionary else {
                    throw A2UIValidationFailure.invalidChoicePickerOptions(componentID: node.id)
                }
                let rawLabel = (dict["label"] as? String)
                    ?? (dict["label"] as? DataBinding<String>)?.value
                    ?? ""
                let value = (dict["value"] as? String)
                    ?? (dict["value"] as? DataBinding<String>)?.value
                    ?? ""
                let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                // value 是绑定标识，须与控件写回的原值一致，只在判空时去掉首尾空白。
                guard !label.isEmpty, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      seenValues.insert(value).inserted else {
                    throw A2UIValidationFailure.invalidChoicePickerOptions(componentID: node.id)
                }
                options.append(A2UIOptionDescriptor(value: value, label: label))
            }
            return options
        }

        if let json = node.jsonValue(for: "options"), let array = json.arrayValue {
            for item in array {
                let label = (item["label"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let value = item["value"]?.stringValue ?? ""
                guard !label.isEmpty, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      seenValues.insert(value).inserted else {
                    throw A2UIValidationFailure.invalidChoicePickerOptions(componentID: node.id)
                }
                options.append(A2UIOptionDescriptor(value: value, label: label))
            }
            return options
        }

        return []
    }

    @MainActor
    static func extractSliderField(
        node: Node,
        surface: SurfaceViewModel,
        rawBindingsByComponentID: [String: String],
        usedPaths: inout Set<String>,
        usedLabels: inout Set<String>,
        addVisibleText: (String) throws -> Void
    ) throws -> A2UIFieldDescriptor {
        guard let path = rawBindingsByComponentID[node.id],
              let binding = node.dataBinding(for: "value") as DataBinding<Double>?,
              case .path(let resolvedPath) = binding.identity,
              resolvedPath == path else {
            throw A2UIValidationFailure.literalInputValueNotAllowed(componentID: node.id)
        }
        guard usedPaths.insert(path).inserted else {
            throw A2UIValidationFailure.duplicateBindingPath(path)
        }

        let label = (node.string(for: "label") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLabel = label.lowercased()
        guard !label.isEmpty, usedLabels.insert(normalizedLabel).inserted else {
            throw A2UIValidationFailure.emptyOrDuplicateFieldLabel(componentID: node.id)
        }
        try addVisibleText(label)

        let minVal = node.double(for: "min") ?? 0
        guard let maxVal = node.double(for: "max"),
              minVal.isFinite, maxVal.isFinite, maxVal > minVal else {
            throw A2UIValidationFailure.invalidSliderRangeOrSteps(componentID: node.id)
        }

        let steps = node.int(for: "steps")
        if let steps {
            guard steps >= 1, steps <= A2UIFormLimits.maxSliderSteps else {
                throw A2UIValidationFailure.invalidSliderRangeOrSteps(componentID: node.id)
            }
        }

        // 严格读取 dataModel 原始 JSONValue，拒绝 "75%" 这类字符串或缺失/越界值。
        guard let rawModelValue = surface.dataModel.get(path),
              let initialNumber = extractFiniteNumber(rawModelValue),
              initialNumber >= minVal, initialNumber <= maxVal else {
            throw A2UIValidationFailure.invalidSliderInitialValue(componentID: node.id)
        }

        let unit = node.extensions?["unit"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedUnit = (unit?.isEmpty == false) ? unit : nil
        if let normalizedUnit {
            try addVisibleText(normalizedUnit)
        }

        return A2UIFieldDescriptor(
            id: node.id,
            path: path,
            label: label,
            kind: .slider(min: minVal, max: maxVal, steps: steps, unit: normalizedUnit),
            defaultValue: .number(initialNumber)
        )
    }
}
