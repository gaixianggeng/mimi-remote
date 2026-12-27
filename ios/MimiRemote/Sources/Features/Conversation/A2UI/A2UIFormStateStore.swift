import A2UICore
import Combine
import Foundation
import OrderedJSON

/// 打开「预览并加入草稿」瞬间冻结的不可变值类型快照。
///
/// 绝不持有可变的 `SurfaceViewModel` / `DataModel` / `MessageProcessor` 引用，
/// 确保用户在预览表打开后发生的任何表单编辑、重载、缓存驱逐或会话切换都不会静默篡改提交内容。
struct A2UIFrozenReviewSnapshot: Identifiable, Equatable, Sendable {
    let id: UUID
    let scope: A2UICardScope
    let selection: SessionSelectionLease
    let destination: ConversationQuoteDestination
    let runtimeID: UUID
    let contentVersion: String
    let editGeneration: UInt64
    let textSummary: String
    let jsonSummary: String
    let fieldCount: Int
}

/// 卡片加载状态：要么原子验证通过并持有隔离的官方 `A2UICardRuntime`，要么安全降级为错误态。
enum A2UICardLoadState {
    case ready(A2UICardRuntime)
    case failed(A2UIValidationFailure)
}

/// 单张 A2UI 卡片的隔离运行时，拥有独立的官方 `MessageProcessor`、`SurfaceViewModel` 与编辑代次。
@MainActor
final class A2UICardRuntime: ObservableObject, Identifiable {
    let scope: A2UICardScope
    nonisolated var id: A2UICardScope { scope }
    /// 同一作用域被驱逐后重建时，旧预览即使内容和编辑代次相同也必须失效。
    let runtimeID = UUID()

    @Published private(set) var document: A2UIValidatedDocument
    @Published private(set) var processor: MessageProcessor
    @Published private(set) var surfaceViewModel: SurfaceViewModel
    @Published private(set) var valuesByFieldID: [String: A2UIFieldValue]
    @Published private(set) var clocksByFieldID: [String: A2UICountdown] = [:]
    @Published private(set) var conflicts: [A2UIFieldConflict] = []
    @Published private(set) var editGeneration: UInt64 = 1

    var contentVersion: String { document.contentVersion }
    var hasUnresolvedConflicts: Bool { !conflicts.isEmpty }

    var hasUserEdits: Bool {
        document.fields.contains { field in
            let current = valuesByFieldID[field.id] ?? field.defaultValue
            return !A2UIFieldValue.semanticallyEqual(current, field.defaultValue)
        } || clocksByFieldID.values.contains { !$0.isReady }
    }

    private var dataObservation: AnyCancellable?
    private var isApplyingProgrammaticWrite = false
    private var conflictOriginFieldsByID: [String: A2UIFieldDescriptor] = [:]
    private let onMutation: () -> Void

    init(
        scope: A2UICardScope,
        document: A2UIValidatedDocument,
        processor: MessageProcessor,
        surfaceViewModel: SurfaceViewModel,
        onMutation: @escaping () -> Void
    ) {
        self.scope = scope
        self.document = document
        self.processor = processor
        self.surfaceViewModel = surfaceViewModel
        self.valuesByFieldID = document.defaultValuesByID
        self.onMutation = onMutation
        observeDataModel(surfaceViewModel)
    }

    /// 从官方 `A2UICore.DataModel` 同步最新绑定值，并把任何用户交互转化为单调递增的 `editGeneration`。
    private func observeDataModel(_ surface: SurfaceViewModel) {
        dataObservation?.cancel()
        dataObservation = surface.dataModel.dataPublisher
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, !self.isApplyingProgrammaticWrite else { return }
                self.syncValuesFromDataModel()
            }
    }

    private func syncValuesFromDataModel() {
        // 冲突横幅未解决前禁止底层表单漂移，防止新编辑与冲突横幅里记录的旧 userValue 脱节。
        guard !hasUnresolvedConflicts else {
            writeValuesToDataModel(valuesByFieldID)
            return
        }

        var updated = valuesByFieldID
        var changed = false

        for field in document.fields {
            guard let modelValue = readFieldValue(for: field, from: surfaceViewModel.dataModel) else {
                continue
            }
            if let existing = updated[field.id],
               A2UIFieldValue.semanticallyEqual(existing, modelValue),
               existing == modelValue {
                continue
            }
            updated[field.id] = modelValue
            changed = true
        }

        guard changed else { return }
        valuesByFieldID = updated
        editGeneration &+= 1
        onMutation()
    }

    /// 供程序化/单测写入或重置字段值：始终通过官方 `DataModel` 写回 `@path`，保证视图与状态同源。
    func setValue(_ value: A2UIFieldValue, forFieldID fieldID: String) {
        guard !hasUnresolvedConflicts,
              let field = document.fieldByID[fieldID],
              isValidValue(value, for: field.kind) else { return }
        let changedValue = valuesByFieldID[fieldID].map { !A2UIFieldValue.semanticallyEqual($0, value) } ?? true
        if changedValue, case .countdown = field.kind {
            clocksByFieldID.removeValue(forKey: fieldID)
        }
        writeValuesToDataModel([fieldID: value])
        valuesByFieldID[fieldID] = value
        editGeneration &+= 1
        onMutation()
    }

    func resetToDefaults() {
        let defaults = document.defaultValuesByID
        writeValuesToDataModel(defaults)
        valuesByFieldID = defaults
        clocksByFieldID.removeAll()
        conflicts.removeAll()
        conflictOriginFieldsByID.removeAll()
        editGeneration &+= 1
        onMutation()
    }

    /// 以原子验证通过的新文档执行三路合并，并重新绑定隔离的官方 `MessageProcessor`。
    func applyReload(
        newDocument: A2UIValidatedDocument,
        newProcessor: MessageProcessor,
        newSurface: SurfaceViewModel
    ) {
        if newDocument.contentVersion == document.contentVersion {
            return
        }
        let previousDocument = document
        let previousValues = valuesByFieldID
        let previousClocks = clocksByFieldID
        let mergeResult = A2UIFormMergeEngine.merge(
            oldDocument: document,
            currentValuesByFieldID: valuesByFieldID,
            activeClockFieldIDs: Set(clocksByFieldID.filter { !$0.value.isReady }.keys),
            existingConflicts: conflicts,
            conflictOriginFieldsByID: conflictOriginFieldsByID,
            newDocument: newDocument,
            emptySelectionLabel: L10n.text("ui.a2ui_empty_selection")
        )
        document = newDocument
        processor = newProcessor
        surfaceViewModel = newSurface
        valuesByFieldID = mergeResult.valuesByFieldID
        conflicts = mergeResult.conflicts
        conflictOriginFieldsByID = mergeResult.conflictOriginFieldsByID

        var preservedClocks: [String: A2UICountdown] = [:]
        // 仅语义变化冲突作废旧计时；兼容的默认值冲突先保留时钟，待用户「保留我的修改」时继续运行或恢复。
        let semanticConflictIDs = Set(
            mergeResult.conflicts.compactMap { conflict -> String? in
                if case .semanticChanged = conflict.kind {
                    return conflict.fieldID
                }
                return nil
            }
        )
        for newField in newDocument.fields {
            guard case .countdown(let newUnit) = newField.kind,
                  let oldField = previousDocument.fieldByID[newField.id],
                  case .countdown(let oldUnit) = oldField.kind,
                  oldUnit == newUnit,
                  oldField.path == newField.path,
                  oldField.label == newField.label,
                  !semanticConflictIDs.contains(newField.id),
                  let clock = previousClocks[newField.id],
                  let oldValue = previousValues[newField.id],
                  let newValue = mergeResult.valuesByFieldID[newField.id],
                  A2UIFieldValue.semanticallyEqual(oldValue, newValue) else {
                continue
            }
            preservedClocks[newField.id] = clock
        }
        clocksByFieldID = preservedClocks

        writeValuesToDataModel(mergeResult.valuesByFieldID)
        observeDataModel(newSurface)
        editGeneration &+= 1
        onMutation()
    }

    func resolveDefaultConflict(fieldID: String, keepUserEdit: Bool) {
        guard let index = conflicts.firstIndex(where: { $0.fieldID == fieldID }),
              case .defaultChanged(_, let userValue, let newDefault) = conflicts[index].kind else {
            return
        }
        let chosen = keepUserEdit ? userValue : newDefault
        conflicts.remove(at: index)
        conflictOriginFieldsByID.removeValue(forKey: fieldID)
        if let field = document.fieldByID[fieldID] {
            writeValuesToDataModel([fieldID: chosen])
            valuesByFieldID[fieldID] = chosen
            if !keepUserEdit {
                clocksByFieldID.removeValue(forKey: fieldID)
            } else if case .countdown(let unit) = field.kind,
                      case .number(let amount) = chosen,
                      let existingClock = clocksByFieldID[fieldID],
                      existingClock.seconds != Int(amount) * unit.seconds {
                clocksByFieldID.removeValue(forKey: fieldID)
            }
        }
        editGeneration &+= 1
        onMutation()
    }

    func acceptSemanticConflict(fieldID: String) {
        guard let index = conflicts.firstIndex(where: { $0.fieldID == fieldID }),
              case .semanticChanged = conflicts[index].kind else {
            return
        }
        conflicts.remove(at: index)
        conflictOriginFieldsByID.removeValue(forKey: fieldID)
        if let field = document.fieldByID[fieldID] {
            writeValuesToDataModel([fieldID: field.defaultValue])
            valuesByFieldID[fieldID] = field.defaultValue
            clocksByFieldID.removeValue(forKey: fieldID)
        }
        editGeneration &+= 1
        onMutation()
    }

    /// 严格按可见组件树遍历顺序生成文本与 JSON 摘要，绝不导出 `DataModel` 中的隐藏键。
    func buildSummaries(
        emptySelectionLabel: String = L10n.text("ui.a2ui_empty_selection"),
        at now: A2UICountdown.Instant = .now
    ) -> (text: String, json: String)? {
        guard !document.fields.isEmpty, !hasUnresolvedConflicts else { return nil }

        var textLines: [String] = []
        var jsonEntries: [String] = []

        for field in document.fields {
            let value = valuesByFieldID[field.id] ?? field.defaultValue
            guard isValidValue(value, for: field.kind) else { return nil }

            let baseFormatted = value.formattedText(for: field.kind, emptySelectionLabel: emptySelectionLabel)
            let formatted: String
            let encodedValue: String?
            if case .countdown = field.kind, let clock = clocksByFieldID[field.id] {
                let withClock = baseFormatted + " · " + clock.reading(at: now).description
                formatted = withClock
                encodedValue = Self.encodeJSONString(withClock)
            } else {
                formatted = baseFormatted
                encodedValue = Self.encodeJSONFieldValue(value, kind: field.kind)
            }
            textLines.append("\(field.label): \(formatted)")

            let encodedKey = Self.encodeJSONString(field.id)
            guard let encodedValue else { return nil }
            jsonEntries.append("  \(encodedKey): \(encodedValue)")
        }

        let textSummary = textLines.joined(separator: "\n")
        let jsonSummary = "{\n" + jsonEntries.joined(separator: ",\n") + "\n}"
        return (textSummary, jsonSummary)
    }

    // MARK: - Visual Extension Runtime Helpers

    func countdown(for fieldID: String) -> A2UICountdown? {
        guard let field = document.fieldByID[fieldID],
              case .countdown(let unit) = field.kind,
              case .number(let amount) = valuesByFieldID[fieldID] ?? field.defaultValue,
              unit.accepts(amount) else {
            return nil
        }
        return clocksByFieldID[fieldID] ?? A2UICountdown(seconds: Int(amount) * unit.seconds)
    }

    func toggleClock(
        _ fieldID: String,
        expecting phase: A2UICountdown.Phase? = nil,
        at now: A2UICountdown.Instant = .now
    ) {
        guard !hasUnresolvedConflicts, var timer = countdown(for: fieldID) else { return }
        // A pause tap arriving just as the clock expires must not restart it.
        if let phase, timer.reading(at: now).phase != phase { return }
        timer.toggle(at: now)
        clocksByFieldID[fieldID] = timer
        editGeneration &+= 1
        onMutation()
    }

    func resetClock(_ fieldID: String) {
        guard clocksByFieldID.removeValue(forKey: fieldID) != nil else { return }
        editGeneration &+= 1
        onMutation()
    }

    func applyPreset(_ number: Double, for fieldID: String, at now: A2UICountdown.Instant = .now) {
        guard !hasUnresolvedConflicts,
              let field = document.fieldByID[fieldID],
              A2UIVisualSchema.acceptsPresetValue(number, for: field.kind) else {
            return
        }
        if case .countdown = field.kind, countdown(for: fieldID)?.reading(at: now).phase == .running {
            return
        }
        setValue(.number(number), forFieldID: fieldID)
    }

    func activeChildID(for branch: A2UIConditional) -> String? {
        guard let field = document.fieldByID[branch.source],
              case .single(let selected) = valuesByFieldID[branch.source] ?? field.defaultValue else {
            return nil
        }
        return selected == branch.equals ? branch.child : branch.otherwise
    }

    /// 按当前可见的组件树顺序配对。同一输入关联多个环时，首个显式指定颜色的环优先。
    var visibleRingsByFieldID: [String: A2UIProgressRing] {
        guard !document.visuals.rings.isEmpty, let rootNode = surfaceViewModel.rootNode else { return [:] }
        var paired: [String: A2UIProgressRing] = [:]
        func visit(_ node: Node) {
            switch node.type {
            case "Column", "Row":
                for child in node.children(for: "children") { visit(child) }
            case "Conditional":
                guard let branch = document.visuals.conditionals[node.id],
                      let targetID = activeChildID(for: branch) else { return }
                if let child = node.child(for: "child"), child.id == targetID {
                    visit(child)
                } else if let otherwise = node.child(for: "otherwise"), otherwise.id == targetID {
                    visit(otherwise)
                }
            case "Illustration":
                if let child = node.child(for: "child") { visit(child) }
            case "ProgressRing":
                guard let ring = document.visuals.rings[node.id],
                      case .field(let fieldID) = ring.input,
                      paired[fieldID]?.tint == nil else { return }
                paired[fieldID] = ring
            default:
                break
            }
        }
        visit(rootNode)
        return paired
    }

    func fraction(for ring: A2UIProgressRing) -> Double? {
        switch ring.input {
        case .fraction(let value):
            return value
        case .field(let id):
            guard let field = document.fieldByID[id] else { return nil }
            let value = valuesByFieldID[id] ?? field.defaultValue
            switch (field.kind, value) {
            case (.slider(let minVal, let maxVal, _, _), .number(let number)):
                return min(1, max(0, (number - minVal) / (maxVal - minVal)))
            case (.singlePicker, .single(let chosen)):
                return A2UIProgressRing.choiceFraction(chosen)
            case (.multiPicker(let options), .multi(let selection)):
                guard !options.isEmpty else { return nil }
                return min(1, max(0, Double(selection.count) / Double(options.count)))
            default:
                return nil
            }
        }
    }

    private func writeValuesToDataModel(_ values: [String: A2UIFieldValue]) {
        isApplyingProgrammaticWrite = true
        defer { isApplyingProgrammaticWrite = false }
        for field in document.fields {
            guard let value = values[field.id] else { continue }
            surfaceViewModel.dataModel.set(field.path, value: value.toJSONValue())
        }
    }

    private func readFieldValue(for field: A2UIFieldDescriptor, from dataModel: DataModel) -> A2UIFieldValue? {
        guard let raw = dataModel.get(field.path) else { return nil }
        switch field.kind {
        case .singlePicker(let options):
            guard case .array(let array) = raw,
                  array.count == 1,
                  case .string(let selected) = array[0],
                  options.contains(where: { $0.value == selected }) else {
                return nil
            }
            return .single(selected)

        case .multiPicker(let options):
            guard case .array(let array) = raw else { return nil }
            let allowed = Set(options.map(\.value))
            var selected: [String] = []
            var seen: Set<String> = []
            for element in array {
                guard case .string(let item) = element,
                      allowed.contains(item),
                      seen.insert(item).inserted else {
                    return nil
                }
                selected.append(item)
            }
            let ordered = options.map(\.value).filter { seen.contains($0) }
            return .multi(ordered)

        case .slider(let minVal, let maxVal, _, _):
            let number: Double
            switch raw {
            case .integer(let intVal):
                number = Double(intVal)
            case .number(let doubleVal) where doubleVal.isFinite:
                number = doubleVal
            default:
                return nil
            }
            let clamped = min(max(number, minVal), maxVal)
            return .number(clamped)

        case .countdown(let unit):
            let number: Double
            switch raw {
            case .integer(let intVal):
                number = Double(intVal)
            case .number(let doubleVal) where doubleVal.isFinite:
                number = doubleVal
            default:
                return nil
            }
            return unit.accepts(number) ? .number(number) : nil
        }
    }

    private func isValidValue(_ value: A2UIFieldValue, for kind: A2UIFieldControlKind) -> Bool {
        switch (value, kind) {
        case (.single(let selected), .singlePicker(let options)):
            return options.contains { $0.value == selected }
        case (.multi(let items), .multiPicker(let options)):
            let allowed = Set(options.map(\.value))
            return Set(items).count == items.count && items.allSatisfy(allowed.contains)
        case (.number(let number), .slider(let minVal, let maxVal, _, _)):
            return number.isFinite && number >= minVal && number <= maxVal
        case (.number(let number), .countdown(let unit)):
            return unit.accepts(number)
        default:
            return false
        }
    }

    private static func encodeJSONString(_ string: String) -> String {
        guard let data = try? JSONEncoder().encode(string),
              let encoded = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return encoded
    }

    private static func encodeJSONFieldValue(_ value: A2UIFieldValue, kind: A2UIFieldControlKind) -> String? {
        switch (value, kind) {
        case (.single(let item), _):
            return encodeJSONString(item)
        case (.multi(let items), .multiPicker(let options)):
            let selected = Set(items)
            let ordered = options.map(\.value).filter { selected.contains($0) }
            return "[" + ordered.map(encodeJSONString).joined(separator: ", ") + "]"
        case (.multi(let items), _):
            return "[" + items.map(encodeJSONString).joined(separator: ", ") + "]"
        case (.number(let number), _):
            guard let data = try? JSONEncoder().encode(number) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

/// 按 `(hostScope, sessionID, messageID, blockOrdinal)` 隔离管理所有 A2UI 卡片运行时与预览确认链路。
@MainActor
final class A2UIFormSessionStore: ObservableObject {
    @Published private(set) var statesByScope: [A2UICardScope: A2UICardLoadState] = [:]
    /// 单调递增版本号，供 SwiftUI 预览 Sheet 监听底层卡片编辑/重载/驱逐并立即感知失效。
    @Published private(set) var stateVersion: UInt64 = 0

    func state(for scope: A2UICardScope) -> A2UICardLoadState? {
        statesByScope[scope]
    }

    func runtime(for scope: A2UICardScope) -> A2UICardRuntime? {
        guard case .ready(let runtime) = statesByScope[scope] else { return nil }
        return runtime
    }

    /// 首次加载或重载一张卡片。如果新载荷未通过严格校验：
    /// - 首次加载：记录 `.failed`，不产生任何可用卡片；
    /// - 已加载卡片重载损坏载荷：原子拒绝并切换到 `.failed`（同时递增 `stateVersion` 使旧预览表立即失效）。
    @discardableResult
    func load(data: Data, for scope: A2UICardScope) -> A2UICardLoadState {
        do {
            let document = try A2UIFormValidator.validate(data: data)
            let instantiated = try A2UIFormValidator.instantiateLiveSurface(from: document)

            if case .ready(let existing) = statesByScope[scope] {
                existing.applyReload(
                    newDocument: document,
                    newProcessor: instantiated.processor,
                    newSurface: instantiated.surface
                )
                bumpVersion()
                return .ready(existing)
            }

            let runtime = A2UICardRuntime(
                scope: scope,
                document: document,
                processor: instantiated.processor,
                surfaceViewModel: instantiated.surface,
                onMutation: { [weak self] in
                    self?.bumpVersion()
                }
            )
            let state = A2UICardLoadState.ready(runtime)
            statesByScope[scope] = state
            bumpVersion()
            return state
        } catch let failure as A2UIValidationFailure {
            let state = A2UICardLoadState.failed(failure)
            statesByScope[scope] = state
            bumpVersion()
            return state
        } catch {
            let state = A2UICardLoadState.failed(.sdkValidationFailed(error.localizedDescription))
            statesByScope[scope] = state
            bumpVersion()
            return state
        }
    }

    @discardableResult
    func load(jsonl: String, for scope: A2UICardScope) -> A2UICardLoadState {
        load(data: Data(jsonl.utf8), for: scope)
    }

    /// 缓存驱逐或会话卸载：移除卡片并使所有基于旧状态的预览快照立即失效。
    func evict(scope: A2UICardScope) {
        guard statesByScope.removeValue(forKey: scope) != nil else { return }
        bumpVersion()
    }

    func evictAll(forSessionID sessionID: SessionID, hostScope: HostScope) {
        let matching = statesByScope.keys.filter {
            $0.sessionID == sessionID && $0.hostScope == hostScope
        }
        guard !matching.isEmpty else { return }
        for scope in matching {
            statesByScope.removeValue(forKey: scope)
        }
        bumpVersion()
    }

    /// 捕获不可变冻结快照供预览表展示与确认。
    func captureReviewSnapshot(
        for scope: A2UICardScope,
        sessionStore: SessionStore
    ) -> A2UIFrozenReviewSnapshot? {
        guard let runtime = runtime(for: scope),
              !runtime.hasUnresolvedConflicts else {
            return nil
        }
        let selection = sessionStore.currentSelectionLease()
        guard selection.hostScope == scope.hostScope,
              selection.sessionID == scope.sessionID,
              let destination = sessionStore.quoteDestination(for: selection),
              let summaries = runtime.buildSummaries() else {
            return nil
        }
        return A2UIFrozenReviewSnapshot(
            id: UUID(),
            scope: scope,
            selection: selection,
            destination: destination,
            runtimeID: runtime.runtimeID,
            contentVersion: runtime.contentVersion,
            editGeneration: runtime.editGeneration,
            textSummary: summaries.text,
            jsonSummary: summaries.json,
            fieldCount: runtime.document.fields.count
        )
    }

    /// 预览和确认时检查卡片实例、内容、编辑代次与引用目标。
    func isSnapshotCurrent(
        _ snapshot: A2UIFrozenReviewSnapshot,
        sessionStore: SessionStore
    ) -> Bool {
        guard let runtime = runtime(for: snapshot.scope),
              !runtime.hasUnresolvedConflicts,
              runtime.runtimeID == snapshot.runtimeID,
              runtime.contentVersion == snapshot.contentVersion,
              runtime.editGeneration == snapshot.editGeneration,
              sessionStore.quoteDestination(for: snapshot.selection) == snapshot.destination else {
            return false
        }
        return true
    }

    private func bumpVersion() {
        stateVersion &+= 1
        objectWillChange.send()
    }
}

/// 单次预览表确认会话：持有一份不可变冻结快照与一次性 `ConversationQuote`（防止重复点击双写草稿）。
@MainActor
final class A2UIFrozenReviewSession: Identifiable {
    let snapshot: A2UIFrozenReviewSnapshot
    let quote: ConversationQuote

    nonisolated var id: UUID { snapshot.id }

    init(snapshot: A2UIFrozenReviewSnapshot) {
        self.snapshot = snapshot
        self.quote = ConversationQuote(selection: snapshot.selection)
    }

    func summary(asJSON: Bool) -> String {
        asJSON ? snapshot.jsonSummary : snapshot.textSummary
    }

    func isCurrent(in formStore: A2UIFormSessionStore, sessionStore: SessionStore) -> Bool {
        formStore.isSnapshotCurrent(snapshot, sessionStore: sessionStore)
    }

    /// 将冻结快照（及可选补充说明）追加到当前会话草稿，仅追加一次，永不自动发送或批准。
    func confirmAppend(
        asJSON: Bool,
        note: String,
        formStore: A2UIFormSessionStore,
        sessionStore: SessionStore
    ) throws {
        // 已成功提交的会话直接幂等返回，防止双击或重复回调写入两份。
        guard !quote.committed else { return }
        guard isCurrent(in: formStore, sessionStore: sessionStore) else {
            throw ConversationQuoteFailure.unavailable
        }
        var payload = summary(asJSON: asJSON)
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNote.isEmpty {
            payload += "\n" + trimmedNote
        }
        try quote.append(to: sessionStore, destination: snapshot.destination, text: payload)
    }
}
