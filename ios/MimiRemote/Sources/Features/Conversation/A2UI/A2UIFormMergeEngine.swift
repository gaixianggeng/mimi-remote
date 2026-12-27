import Foundation

/// 不可自动合并的语义变化原因（需用户显式确认采用更新，不得静默强转或吞掉编辑）。
enum A2UISemanticConflictReason: Equatable, Sendable {
    case bindingPathChanged
    case labelChanged
    case controlKindChanged
    case optionLabelChanged
    case selectedOptionRemoved
    case scaleOrUnitChanged
    case fieldRemoved
}

/// 表单重载后的单字段冲突条目。
struct A2UIFieldConflict: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// 同语义控件的默认值变化且用户持有非默认编辑：允许「保留我的修改」或「采用新默认值」。
        case defaultChanged(
            oldDefault: A2UIFieldValue,
            userValue: A2UIFieldValue,
            newDefault: A2UIFieldValue
        )
        /// 控件语义/类型/标题/刻度/单位/选项含义变化或被删除：不可自动合并，需用户确认。
        case semanticChanged(
            reason: A2UISemanticConflictReason,
            previousUserDisplay: String,
            newDefaultDisplay: String?
        )
    }

    let id: String
    let fieldID: String
    let label: String
    let kind: Kind
}

/// 三路合并 `(oldDefault, userEdit, newDefault)` 的纯函数输出。
/// `conflictOriginFieldsByID` 保留尚未解决冲突字段的原始基线定义，供连续重载（v1 -> v2 -> v3）继承。
struct A2UIMergeResult: Equatable, Sendable {
    let valuesByFieldID: [String: A2UIFieldValue]
    let conflicts: [A2UIFieldConflict]
    let conflictOriginFieldsByID: [String: A2UIFieldDescriptor]
}

/// 负责在卡片重载新版本 `.a2ui.jsonl` 时执行确定性三路语义合并。
///
/// 合并维度绑定稳定组件 ID、`@path`、控件类型（单选/多选/滑块）、刻度与单位，以及
/// 选项 `(value -> label)` 映射。展示顺序变化不影响语义相等性，因此重排选项会无冲突保留用户选择。
/// 若连续发生重载而此前冲突仍未解决，未决冲突会沿原始基线继续保留或升级，绝不静默消失。
enum A2UIFormMergeEngine {
    static func merge(
        oldDocument: A2UIValidatedDocument,
        currentValuesByFieldID: [String: A2UIFieldValue],
        activeClockFieldIDs: Set<String> = [],
        existingConflicts: [A2UIFieldConflict] = [],
        conflictOriginFieldsByID: [String: A2UIFieldDescriptor] = [:],
        newDocument: A2UIValidatedDocument,
        emptySelectionLabel: String
    ) -> A2UIMergeResult {
        let oldFieldsByID = oldDocument.fieldByID
        let newFieldsByID = newDocument.fieldByID
        let existingConflictsByFieldID = Dictionary(
            uniqueKeysWithValues: existingConflicts.map { ($0.fieldID, $0) }
        )

        var mergedValues: [String: A2UIFieldValue] = [:]
        var conflicts: [A2UIFieldConflict] = []
        var nextOriginFieldsByID: [String: A2UIFieldDescriptor] = [:]
        var handledFieldIDs: Set<String> = []

        for newField in newDocument.fields {
            handledFieldIDs.insert(newField.id)

            // 1. 优先继承尚未解决的历史冲突，避免 v1 -> v2 -> v3 连续重载悄悄抹掉冲突横幅。
            if let existingConflict = existingConflictsByFieldID[newField.id] {
                switch existingConflict.kind {
                case .defaultChanged(let originalDefault, let originalUserValue, _):
                    let baselineField = conflictOriginFieldsByID[newField.id] ?? oldFieldsByID[newField.id]
                    if let baselineField,
                       let semanticReason = semanticIncompatibility(
                           oldField: baselineField,
                           newField: newField,
                           userValue: originalUserValue
                       ) {
                        mergedValues[newField.id] = newField.defaultValue
                        conflicts.append(
                            A2UIFieldConflict(
                                id: "semantic:\(newField.id)",
                                fieldID: newField.id,
                                label: newField.label,
                                kind: .semanticChanged(
                                    reason: semanticReason,
                                    previousUserDisplay: originalUserValue.formattedText(
                                        for: baselineField.kind,
                                        emptySelectionLabel: emptySelectionLabel
                                    ),
                                    newDefaultDisplay: newField.defaultValue.formattedText(
                                        for: newField.kind,
                                        emptySelectionLabel: emptySelectionLabel
                                    )
                                )
                            )
                        )
                        nextOriginFieldsByID[newField.id] = baselineField
                        continue
                    }

                    let normalizedUserValue = normalizeValue(originalUserValue, for: newField.kind)
                    if A2UIFieldValue.semanticallyEqual(originalDefault, newField.defaultValue)
                        || A2UIFieldValue.semanticallyEqual(normalizedUserValue, newField.defaultValue) {
                        // 新默认值退回原始默认值，或恰好与用户选择一致：冲突自然消除并保留用户值。
                        mergedValues[newField.id] = normalizedUserValue
                    } else {
                        mergedValues[newField.id] = normalizedUserValue
                        conflicts.append(
                            A2UIFieldConflict(
                                id: "default:\(newField.id)",
                                fieldID: newField.id,
                                label: newField.label,
                                kind: .defaultChanged(
                                    oldDefault: originalDefault,
                                    userValue: normalizedUserValue,
                                    newDefault: newField.defaultValue
                                )
                            )
                        )
                        if let baselineField {
                            nextOriginFieldsByID[newField.id] = baselineField
                        }
                    }
                    continue

                case .semanticChanged(let reason, let previousUserDisplay, _):
                    // 用户尚未确认放弃原有编辑：继续保留确认横幅，并将展示的新默认值更新到最新版本。
                    mergedValues[newField.id] = newField.defaultValue
                    conflicts.append(
                        A2UIFieldConflict(
                            id: existingConflict.id,
                            fieldID: newField.id,
                            label: newField.label,
                            kind: .semanticChanged(
                                reason: reason,
                                previousUserDisplay: previousUserDisplay,
                                newDefaultDisplay: newField.defaultValue.formattedText(
                                    for: newField.kind,
                                    emptySelectionLabel: emptySelectionLabel
                                )
                            )
                        )
                    )
                    if let baselineField = conflictOriginFieldsByID[newField.id] {
                        nextOriginFieldsByID[newField.id] = baselineField
                    }
                    continue
                }
            }

            guard let oldField = oldFieldsByID[newField.id] else {
                // 新出现的字段直接采用新默认值。
                mergedValues[newField.id] = newField.defaultValue
                continue
            }

            let currentValue = currentValuesByFieldID[oldField.id] ?? oldField.defaultValue
            let hasUserEdit = !A2UIFieldValue.semanticallyEqual(currentValue, oldField.defaultValue)
                || activeClockFieldIDs.contains(oldField.id)

            // 用户从未修改，或修改后已手动改回旧默认值：直接无冲突采用新默认值。
            guard hasUserEdit else {
                mergedValues[newField.id] = newField.defaultValue
                continue
            }

            if let semanticReason = semanticIncompatibility(
                oldField: oldField,
                newField: newField,
                userValue: currentValue
            ) {
                // 不可自动合并的语义变化：界面先落到安全有效的新默认值，同时挂起显式确认冲突。
                mergedValues[newField.id] = newField.defaultValue
                conflicts.append(
                    A2UIFieldConflict(
                        id: "semantic:\(newField.id)",
                        fieldID: newField.id,
                        label: newField.label,
                        kind: .semanticChanged(
                            reason: semanticReason,
                            previousUserDisplay: currentValue.formattedText(
                                for: oldField.kind,
                                emptySelectionLabel: emptySelectionLabel
                            ),
                            newDefaultDisplay: newField.defaultValue.formattedText(
                                for: newField.kind,
                                emptySelectionLabel: emptySelectionLabel
                            )
                        )
                    )
                )
                nextOriginFieldsByID[newField.id] = oldField
                continue
            }

            // 语义完全兼容：如果新默认值未变，或新默认值恰好与用户修改收敛，静默保留用户修改。
            let normalizedUserValue = normalizeValue(currentValue, for: newField.kind)
            if A2UIFieldValue.semanticallyEqual(oldField.defaultValue, newField.defaultValue)
                || A2UIFieldValue.semanticallyEqual(normalizedUserValue, newField.defaultValue) {
                mergedValues[newField.id] = normalizedUserValue
            } else {
                // 默认值变化且与用户修改不同：保留用户当前值并弹出「保留 / 采用新默认」冲突。
                mergedValues[newField.id] = normalizedUserValue
                conflicts.append(
                    A2UIFieldConflict(
                        id: "default:\(newField.id)",
                        fieldID: newField.id,
                        label: newField.label,
                        kind: .defaultChanged(
                            oldDefault: oldField.defaultValue,
                            userValue: normalizedUserValue,
                            newDefault: newField.defaultValue
                        )
                    )
                )
                nextOriginFieldsByID[newField.id] = oldField
            }
        }

        // 2. 保留此前未决、且在最新版本中仍缺席的冲突（含先前已移除或新被移除的默认值/语义冲突）。
        for existingConflict in existingConflicts where !handledFieldIDs.contains(existingConflict.fieldID) {
            handledFieldIDs.insert(existingConflict.fieldID)
            switch existingConflict.kind {
            case .defaultChanged(_, let originalUserValue, _):
                let baselineField = conflictOriginFieldsByID[existingConflict.fieldID]
                    ?? oldFieldsByID[existingConflict.fieldID]
                let previousDisplay = baselineField.map {
                    originalUserValue.formattedText(
                        for: $0.kind,
                        emptySelectionLabel: emptySelectionLabel
                    )
                } ?? ""
                conflicts.append(
                    A2UIFieldConflict(
                        id: "removed:\(existingConflict.fieldID)",
                        fieldID: existingConflict.fieldID,
                        label: existingConflict.label,
                        kind: .semanticChanged(
                            reason: .fieldRemoved,
                            previousUserDisplay: previousDisplay,
                            newDefaultDisplay: nil
                        )
                    )
                )
                if let baselineField {
                    nextOriginFieldsByID[existingConflict.fieldID] = baselineField
                }

            case .semanticChanged(_, let previousUserDisplay, _):
                conflicts.append(
                    A2UIFieldConflict(
                        id: "removed:\(existingConflict.fieldID)",
                        fieldID: existingConflict.fieldID,
                        label: existingConflict.label,
                        kind: .semanticChanged(
                            reason: .fieldRemoved,
                            previousUserDisplay: previousUserDisplay,
                            newDefaultDisplay: nil
                        )
                    )
                )
                if let baselineField = conflictOriginFieldsByID[existingConflict.fieldID] {
                    nextOriginFieldsByID[existingConflict.fieldID] = baselineField
                }
            }
        }

        // 3. 本次新删除且用户持有非默认编辑的旧字段：记录需确认的移除冲突，避免编辑无声消失。
        for oldField in oldDocument.fields
            where newFieldsByID[oldField.id] == nil && !handledFieldIDs.contains(oldField.id) {
            let currentValue = currentValuesByFieldID[oldField.id] ?? oldField.defaultValue
            guard !A2UIFieldValue.semanticallyEqual(currentValue, oldField.defaultValue)
                || activeClockFieldIDs.contains(oldField.id) else {
                continue
            }
            conflicts.append(
                A2UIFieldConflict(
                    id: "removed:\(oldField.id)",
                    fieldID: oldField.id,
                    label: oldField.label,
                    kind: .semanticChanged(
                        reason: .fieldRemoved,
                        previousUserDisplay: currentValue.formattedText(
                            for: oldField.kind,
                            emptySelectionLabel: emptySelectionLabel
                        ),
                        newDefaultDisplay: nil
                    )
                )
            )
            nextOriginFieldsByID[oldField.id] = oldField
        }

        return A2UIMergeResult(
            valuesByFieldID: mergedValues,
            conflicts: conflicts,
            conflictOriginFieldsByID: nextOriginFieldsByID
        )
    }

    private static func semanticIncompatibility(
        oldField: A2UIFieldDescriptor,
        newField: A2UIFieldDescriptor,
        userValue: A2UIFieldValue
    ) -> A2UISemanticConflictReason? {
        if oldField.path != newField.path {
            return .bindingPathChanged
        }
        if oldField.label != newField.label {
            return .labelChanged
        }

        switch (oldField.kind, newField.kind) {
        case (.singlePicker(let oldOptions), .singlePicker(let newOptions)):
            return pickerIncompatibility(
                oldOptions: oldOptions,
                newOptions: newOptions,
                selectedValues: extractSelectedValues(from: userValue)
            )

        case (.multiPicker(let oldOptions), .multiPicker(let newOptions)):
            return pickerIncompatibility(
                oldOptions: oldOptions,
                newOptions: newOptions,
                selectedValues: extractSelectedValues(from: userValue)
            )

        case (
            .slider(let oldMin, let oldMax, let oldSteps, let oldUnit),
            .slider(let newMin, let newMax, let newSteps, let newUnit)
        ):
            if abs(oldMin - newMin) > 1e-9
                || abs(oldMax - newMax) > 1e-9
                || oldSteps != newSteps
                || oldUnit != newUnit {
                return .scaleOrUnitChanged
            }
            return nil

        case (.countdown(let oldUnit), .countdown(let newUnit)):
            return oldUnit == newUnit ? nil : .scaleOrUnitChanged

        default:
            return .controlKindChanged
        }
    }

    private static func pickerIncompatibility(
        oldOptions: [A2UIOptionDescriptor],
        newOptions: [A2UIOptionDescriptor],
        selectedValues: [String]
    ) -> A2UISemanticConflictReason? {
        let oldMap = Dictionary(uniqueKeysWithValues: oldOptions.map { ($0.value, $0.label) })
        let newMap = Dictionary(uniqueKeysWithValues: newOptions.map { ($0.value, $0.label) })

        for selected in selectedValues where newMap[selected] == nil {
            return .selectedOptionRemoved
        }
        // 比较稳定 value -> label 映射，忽略展示顺序；只要共享选项的含义文案变了即不可自动合并。
        for (value, oldLabel) in oldMap {
            if let newLabel = newMap[value], newLabel != oldLabel {
                return .optionLabelChanged
            }
        }
        return nil
    }

    private static func extractSelectedValues(from value: A2UIFieldValue) -> [String] {
        switch value {
        case .single(let item):
            return [item]
        case .multi(let items):
            return items
        case .number:
            return []
        }
    }

    /// 按新选项的展示顺序规范化多选数组，避免展示顺序调整造成不稳定序列化。
    private static func normalizeValue(
        _ value: A2UIFieldValue,
        for kind: A2UIFieldControlKind
    ) -> A2UIFieldValue {
        switch (value, kind) {
        case (.multi(let items), .multiPicker(let options)):
            let selected = Set(items)
            let ordered = options.map(\.value).filter { selected.contains($0) }
            return .multi(ordered)
        default:
            return value
        }
    }
}
