import BasicCatalog
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class A2UIFormStateAndReviewTests: XCTestCase, HostedAccessibilityQuerying {
    private let basicCatalogURI = V10BasicCatalog.catalogURI

    private let hostA = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)
    private let hostB = HostScope(profileID: "host-b", installationID: "inst-b", generation: 1)

    func testSameSurfaceIDAcrossScopesIsCompletelyIsolated() throws {
        let formStore = A2UIFormSessionStore()
        let jsonl = makeLaneSurface(surfaceID: "sharedForm", defaultLane: "staging")

        let scopeBlock0 = A2UICardScope(hostScope: hostA, sessionID: "sess-1", messageID: "msg-1", blockOrdinal: 0)
        let scopeBlock1 = A2UICardScope(hostScope: hostA, sessionID: "sess-1", messageID: "msg-1", blockOrdinal: 1)
        let scopeOtherMessage = A2UICardScope(hostScope: hostA, sessionID: "sess-1", messageID: "msg-2", blockOrdinal: 0)
        let scopeOtherSession = A2UICardScope(hostScope: hostA, sessionID: "sess-2", messageID: "msg-1", blockOrdinal: 0)
        let scopeOtherHost = A2UICardScope(hostScope: hostB, sessionID: "sess-1", messageID: "msg-1", blockOrdinal: 0)

        for scope in [scopeBlock0, scopeBlock1, scopeOtherMessage, scopeOtherSession, scopeOtherHost] {
            formStore.load(jsonl: jsonl, for: scope)
        }

        let runtime0 = try XCTUnwrap(formStore.runtime(for: scopeBlock0))
        let runtime1 = try XCTUnwrap(formStore.runtime(for: scopeBlock1))
        let runtimeMsg2 = try XCTUnwrap(formStore.runtime(for: scopeOtherMessage))
        let runtimeSess2 = try XCTUnwrap(formStore.runtime(for: scopeOtherSession))
        let runtimeHostB = try XCTUnwrap(formStore.runtime(for: scopeOtherHost))

        runtime0.setValue(.single("prod"), forFieldID: "lanePicker")
        runtime1.setValue(.single("canary"), forFieldID: "lanePicker")

        XCTAssertEqual(runtime0.valuesByFieldID["lanePicker"], .single("prod"))
        XCTAssertEqual(runtime1.valuesByFieldID["lanePicker"], .single("canary"))
        XCTAssertEqual(runtimeMsg2.valuesByFieldID["lanePicker"], .single("staging"))
        XCTAssertEqual(runtimeSess2.valuesByFieldID["lanePicker"], .single("staging"))
        XCTAssertEqual(runtimeHostB.valuesByFieldID["lanePicker"], .single("staging"))

        // 验证官方底层 DataModel 同样完全隔离。
        XCTAssertEqual(runtime0.surfaceViewModel.dataModel.get("/deploy/lane"), .array([.string("prod")]))
        XCTAssertEqual(runtime1.surfaceViewModel.dataModel.get("/deploy/lane"), .array([.string("canary")]))
        XCTAssertEqual(runtimeMsg2.surfaceViewModel.dataModel.get("/deploy/lane"), .array([.string("staging")]))
    }

    func testReadOnlyVisualReplayUsesOriginalSelectionAndCannotOpenDraftReview() throws {
        let session = makeStore(writable: false)
        let scope = A2UICardScope(
            hostScope: session.appStore.activeHostScope, sessionID: "thread", messageID: "history", blockOrdinal: 0
        )
        let forms = A2UIFormSessionStore()
        let data = Data(A2UIVisualExamples.progress.utf8)
        forms.load(data: data, for: scope)
        let live = try XCTUnwrap(forms.runtime(for: scope))
        live.applyPreset(10, for: "checks")
        XCTAssertEqual(live.valuesByFieldID["checks"], .number(10))
        XCTAssertNil(forms.captureReviewSnapshot(for: scope, sessionStore: session))

        forms.evict(scope: scope)
        forms.load(data: data, for: scope)
        let replay = try XCTUnwrap(forms.runtime(for: scope))
        let ring = try XCTUnwrap(replay.visibleRingsByFieldID["checks"])
        XCTAssertEqual(ring.tint, 0x385BBA)
        XCTAssertEqual(replay.fraction(for: ring) ?? -1, 0.7, accuracy: 1e-6)
        XCTAssertFalse(replay.hasUserEdits)
        XCTAssertNil(forms.captureReviewSnapshot(for: scope, sessionStore: session))
        XCTAssertTrue(session.composerDraft(for: .session("thread")).text.isEmpty)
    }

    func testThreeWayMergeOptionReorderPreservesSelectionsWithoutConflict() throws {
        let formStore = A2UIFormSessionStore()
        let scope = A2UICardScope(hostScope: hostA, sessionID: "thread", messageID: "m1", blockOrdinal: 0)

        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: scope)
        let runtime = try XCTUnwrap(formStore.runtime(for: scope))
        runtime.setValue(.single("device"), forFieldID: "frameworkPicker")
        runtime.setValue(.multi(["unit", "dark"]), forFieldID: "featuresPicker")
        runtime.setValue(.number(90), forFieldID: "timeoutSlider")

        let reordered = """
        {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["titleText","frameworkPicker","featuresPicker","timeoutSlider"]},{"id":"titleText","component":"Text","text":"Reordered options","variant":"body"},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","displayStyle":"chips","options":[{"label":"Mac Catalyst","value":"catalyst"},{"label":"Physical iPad","value":"device"},{"label":"iOS Simulator","value":"simulator"}],"value":{"@path":"/plan/target"}},{"id":"featuresPicker","component":"ChoicePicker","label":"Verification checks","variant":"multipleSelection","displayStyle":"checkbox","options":[{"label":"Dark appearance","value":"dark"},{"label":"UI smoke","value":"ui"},{"label":"Unit tests","value":"unit"}],"value":{"@path":"/plan/checks"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":10,"max":120,"steps":11,"value":{"@path":"/plan/timeoutSeconds"},"@metadata":{"extensions":{"unit":"s"}}}],"dataModel":{"plan":{"target":["simulator"],"checks":["unit","ui"],"timeoutSeconds":60}}}}
        """
        formStore.load(jsonl: reordered, for: scope)

        XCTAssertTrue(runtime.conflicts.isEmpty)
        XCTAssertEqual(runtime.valuesByFieldID["frameworkPicker"], .single("device"))
        // 按新选项展示顺序规范化，语义集合完全保留。
        XCTAssertEqual(runtime.valuesByFieldID["featuresPicker"], .multi(["dark", "unit"]))
        XCTAssertEqual(runtime.valuesByFieldID["timeoutSlider"], .number(90))
    }

    func testThreeWayMergeDefaultConflictKeepVsAcceptAndEditRevertToDefault() throws {
        let formStore = A2UIFormSessionStore()
        let scope = A2UICardScope(hostScope: hostA, sessionID: "thread", messageID: "m1", blockOrdinal: 0)

        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: scope)
        let runtime = try XCTUnwrap(formStore.runtime(for: scope))

        // 编辑 frameworkPicker，编辑后手动改回原默认值 timeoutSlider（应视作未修改，无冲突采纳新默认）。
        runtime.setValue(.single("device"), forFieldID: "frameworkPicker")
        runtime.setValue(.number(100), forFieldID: "timeoutSlider")
        runtime.setValue(.number(60), forFieldID: "timeoutSlider")

        let changedDefaults = """
        {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["frameworkPicker","featuresPicker","timeoutSlider"]},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","options":[{"label":"iOS Simulator","value":"simulator"},{"label":"Physical iPad","value":"device"},{"label":"Mac Catalyst","value":"catalyst"}],"value":{"@path":"/plan/target"}},{"id":"featuresPicker","component":"ChoicePicker","label":"Verification checks","variant":"multipleSelection","options":[{"label":"Unit tests","value":"unit"},{"label":"UI smoke","value":"ui"},{"label":"Dark appearance","value":"dark"}],"value":{"@path":"/plan/checks"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":10,"max":120,"steps":11,"value":{"@path":"/plan/timeoutSeconds"},"@metadata":{"extensions":{"unit":"s"}}}],"dataModel":{"plan":{"target":["catalyst"],"checks":["unit","ui"],"timeoutSeconds":90}}}}
        """
        formStore.load(jsonl: changedDefaults, for: scope)

        // timeoutSlider 因已改回原默认，无冲突采纳 90；仅 frameworkPicker 触发默认值冲突。
        XCTAssertEqual(runtime.valuesByFieldID["timeoutSlider"], .number(90))
        XCTAssertEqual(runtime.conflicts.count, 1)
        XCTAssertEqual(runtime.conflicts[0].fieldID, "frameworkPicker")
        guard case .defaultChanged(let oldDefault, let userValue, let newDefault) = runtime.conflicts[0].kind else {
            return XCTFail("Expected defaultChanged conflict")
        }
        XCTAssertEqual(oldDefault, .single("simulator"))
        XCTAssertEqual(userValue, .single("device"))
        XCTAssertEqual(newDefault, .single("catalyst"))

        // 未解决冲突前无法生成摘要。
        XCTAssertNil(runtime.buildSummaries())

        // 选择保留用户修改。
        runtime.resolveDefaultConflict(fieldID: "frameworkPicker", keepUserEdit: true)
        XCTAssertTrue(runtime.conflicts.isEmpty)
        XCTAssertEqual(runtime.valuesByFieldID["frameworkPicker"], .single("device"))
        XCTAssertNotNil(runtime.buildSummaries())

        // 再次重载使默认值回到 simulator，再选择采用新默认值。
        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: scope)
        XCTAssertEqual(runtime.conflicts.count, 1)
        runtime.resolveDefaultConflict(fieldID: "frameworkPicker", keepUserEdit: false)
        XCTAssertTrue(runtime.conflicts.isEmpty)
        XCTAssertEqual(runtime.valuesByFieldID["frameworkPicker"], .single("simulator"))
    }

    func testThreeWayMergeSemanticConflictsRequireExplicitConfirmation() throws {
        // 1. 标题/标签变更
        try assertSemanticConflict(
            oldJSONL: makeLaneSurface(label: "Release lane", defaultLane: "staging"),
            editFieldID: "lanePicker",
            editValue: .single("prod"),
            newJSONL: makeLaneSurface(label: "Deployment environment", defaultLane: "staging"),
            expectedReason: .labelChanged
        )

        // 2. 单位/刻度/范围变更
        let oldSlider = makeSliderSurface(min: 10, max: 120, steps: 11, unit: "s", defaultValue: 60)
        let newSliderUnit = makeSliderSurface(min: 10, max: 120, steps: 11, unit: "min", defaultValue: 60)
        try assertSemanticConflict(
            oldJSONL: oldSlider,
            editFieldID: "timeoutSlider",
            editValue: .number(80),
            newJSONL: newSliderUnit,
            expectedReason: .scaleOrUnitChanged
        )
        let newSliderRange = makeSliderSurface(min: 10, max: 240, steps: 23, unit: "s", defaultValue: 60)
        try assertSemanticConflict(
            oldJSONL: oldSlider,
            editFieldID: "timeoutSlider",
            editValue: .number(80),
            newJSONL: newSliderRange,
            expectedReason: .scaleOrUnitChanged
        )

        // 3. 多选 <-> 单选切换
        let multiSurface = """
        {"version":"1.0","createSurface":{"surfaceId":"s1","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["lanePicker"]},{"id":"lanePicker","component":"ChoicePicker","label":"Release lane","variant":"multipleSelection","options":[{"label":"Staging","value":"staging"},{"label":"Canary","value":"canary"},{"label":"Prod","value":"prod"}],"value":{"@path":"/deploy/lane"}}],"dataModel":{"deploy":{"lane":["staging"]}}}}
        """
        try assertSemanticConflict(
            oldJSONL: multiSurface,
            editFieldID: "lanePicker",
            editValue: .multi(["staging", "prod"]),
            newJSONL: makeLaneSurface(surfaceID: "s1", defaultLane: "staging"),
            expectedReason: .controlKindChanged
        )

        // 4. 选项含义文案变化
        let renamedOption = """
        {"version":"1.0","createSurface":{"surfaceId":"s1","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["lanePicker"]},{"id":"lanePicker","component":"ChoicePicker","label":"Release lane","variant":"mutuallyExclusive","options":[{"label":"Staging","value":"staging"},{"label":"Canary","value":"canary"},{"label":"External Prod","value":"prod"}],"value":{"@path":"/deploy/lane"}}],"dataModel":{"deploy":{"lane":["staging"]}}}}
        """
        try assertSemanticConflict(
            oldJSONL: makeLaneSurface(surfaceID: "s1", defaultLane: "staging"),
            editFieldID: "lanePicker",
            editValue: .single("prod"),
            newJSONL: renamedOption,
            expectedReason: .optionLabelChanged
        )

        // 5. 已选选项被移除
        let removedOption = """
        {"version":"1.0","createSurface":{"surfaceId":"s1","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["lanePicker"]},{"id":"lanePicker","component":"ChoicePicker","label":"Release lane","variant":"mutuallyExclusive","options":[{"label":"Staging","value":"staging"},{"label":"Canary","value":"canary"}],"value":{"@path":"/deploy/lane"}}],"dataModel":{"deploy":{"lane":["staging"]}}}}
        """
        try assertSemanticConflict(
            oldJSONL: makeLaneSurface(surfaceID: "s1", defaultLane: "staging"),
            editFieldID: "lanePicker",
            editValue: .single("prod"),
            newJSONL: removedOption,
            expectedReason: .selectedOptionRemoved
        )

        // 6. 字段被删除
        let fieldRemoved = """
        {"version":"1.0","createSurface":{"surfaceId":"s1","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["txt"]},{"id":"txt","component":"Text","text":"Done","variant":"body"}],"dataModel":{}}}
        """
        try assertSemanticConflict(
            oldJSONL: makeLaneSurface(surfaceID: "s1", defaultLane: "staging"),
            editFieldID: "lanePicker",
            editValue: .single("prod"),
            newJSONL: fieldRemoved,
            expectedReason: .fieldRemoved
        )

        // 7. 绑定 @path 变更
        let movedPath = """
        {"version":"1.0","createSurface":{"surfaceId":"s1","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["lanePicker"]},{"id":"lanePicker","component":"ChoicePicker","label":"Release lane","variant":"mutuallyExclusive","options":[{"label":"Staging","value":"staging"},{"label":"Canary","value":"canary"},{"label":"Prod","value":"prod"}],"value":{"@path":"/deploy/targetLane"}}],"dataModel":{"deploy":{"targetLane":["staging"]}}}}
        """
        try assertSemanticConflict(
            oldJSONL: makeLaneSurface(surfaceID: "s1", defaultLane: "staging"),
            editFieldID: "lanePicker",
            editValue: .single("prod"),
            newJSONL: movedPath,
            expectedReason: .bindingPathChanged
        )
    }

    func testConsecutiveReloadsPreserveUnresolvedConflictsAndBlockEditsUntilResolved() throws {
        let formStore = A2UIFormSessionStore()
        let scope = A2UICardScope(hostScope: hostA, sessionID: "thread", messageID: "m-consec", blockOrdinal: 0)

        // v1：包含单选、滑块与将被删除的旧字段。
        let v1 = """
        {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["captionText","frameworkPicker","timeoutSlider","legacyPicker"]},{"id":"captionText","component":"Text","text":"v1","variant":"caption"},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","options":[{"label":"iOS Simulator","value":"simulator"},{"label":"Physical iPad","value":"device"},{"label":"Mac Catalyst","value":"catalyst"}],"value":{"@path":"/plan/target"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":10,"max":120,"steps":11,"value":{"@path":"/plan/timeout"},"@metadata":{"extensions":{"unit":"s"}}},{"id":"legacyPicker","component":"ChoicePicker","label":"Legacy channel","variant":"mutuallyExclusive","options":[{"label":"Stable","value":"stable"},{"label":"Beta","value":"beta"}],"value":{"@path":"/plan/channel"}}],"dataModel":{"plan":{"target":["simulator"],"timeout":60,"channel":["stable"]}}}}
        """
        formStore.load(jsonl: v1, for: scope)
        let runtime = try XCTUnwrap(formStore.runtime(for: scope))
        runtime.setValue(.single("device"), forFieldID: "frameworkPicker")
        runtime.setValue(.number(80), forFieldID: "timeoutSlider")
        runtime.setValue(.single("beta"), forFieldID: "legacyPicker")

        // v2：frameworkPicker 默认值变更、timeoutSlider 单位变更、legacyPicker 被删除。
        let v2 = """
        {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["captionText","frameworkPicker","timeoutSlider"]},{"id":"captionText","component":"Text","text":"v2","variant":"caption"},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","options":[{"label":"iOS Simulator","value":"simulator"},{"label":"Physical iPad","value":"device"},{"label":"Mac Catalyst","value":"catalyst"}],"value":{"@path":"/plan/target"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":1,"max":10,"steps":9,"value":{"@path":"/plan/timeout"},"@metadata":{"extensions":{"unit":"min"}}}],"dataModel":{"plan":{"target":["catalyst"],"timeout":2}}}}
        """
        formStore.load(jsonl: v2, for: scope)
        XCTAssertEqual(runtime.conflicts.count, 3)

        // 未解决冲突前禁止修改表单值（包括底层 DataModel 回调）。
        runtime.setValue(.single("simulator"), forFieldID: "frameworkPicker")
        XCTAssertEqual(runtime.valuesByFieldID["frameworkPicker"], .single("device"))
        runtime.surfaceViewModel.dataModel.set("/plan/target", value: .array([.string("simulator")]))
        XCTAssertEqual(runtime.valuesByFieldID["frameworkPicker"], .single("device"))
        XCTAssertEqual(runtime.surfaceViewModel.dataModel.get("/plan/target"), .array([.string("device")]))

        // v3 在用户解决前紧接着到来（仅更新 caption 且把 timeoutSlider 新默认改为 3 min）：
        // 三条未决冲突必须全部保留，且 timeoutSlider 展示的新默认值同步更新为 "3 min"。
        let v3 = """
        {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["captionText","frameworkPicker","timeoutSlider"]},{"id":"captionText","component":"Text","text":"v3 caption updated","variant":"caption"},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","options":[{"label":"iOS Simulator","value":"simulator"},{"label":"Physical iPad","value":"device"},{"label":"Mac Catalyst","value":"catalyst"}],"value":{"@path":"/plan/target"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":1,"max":10,"steps":9,"value":{"@path":"/plan/timeout"},"@metadata":{"extensions":{"unit":"min"}}}],"dataModel":{"plan":{"target":["catalyst"],"timeout":3}}}}
        """
        formStore.load(jsonl: v3, for: scope)
        XCTAssertEqual(runtime.conflicts.count, 3)

        let defaultConflict = try XCTUnwrap(runtime.conflicts.first { $0.fieldID == "frameworkPicker" })
        XCTAssertEqual(
            defaultConflict.kind,
            .defaultChanged(oldDefault: .single("simulator"), userValue: .single("device"), newDefault: .single("catalyst"))
        )

        let semanticConflict = try XCTUnwrap(runtime.conflicts.first { $0.fieldID == "timeoutSlider" })
        XCTAssertEqual(
            semanticConflict.kind,
            .semanticChanged(reason: .scaleOrUnitChanged, previousUserDisplay: "80 s", newDefaultDisplay: "3 min")
        )
        XCTAssertEqual(runtime.valuesByFieldID["timeoutSlider"], .number(3))

        let removedConflict = try XCTUnwrap(runtime.conflicts.first { $0.fieldID == "legacyPicker" })
        XCTAssertEqual(
            removedConflict.kind,
            .semanticChanged(reason: .fieldRemoved, previousUserDisplay: "Beta", newDefaultDisplay: nil)
        )

        // 逐条解决后恢复可编辑与可生成摘要。
        runtime.resolveDefaultConflict(fieldID: "frameworkPicker", keepUserEdit: true)
        runtime.acceptSemanticConflict(fieldID: "timeoutSlider")
        runtime.acceptSemanticConflict(fieldID: "legacyPicker")
        XCTAssertTrue(runtime.conflicts.isEmpty)
        XCTAssertEqual(runtime.valuesByFieldID["frameworkPicker"], .single("device"))
        XCTAssertEqual(runtime.valuesByFieldID["timeoutSlider"], .number(3))
        XCTAssertNotNil(runtime.buildSummaries())
    }

    func testEmptyMultiSelectFormattingAndSingleSelectRequirement() throws {
        let formStore = A2UIFormSessionStore()
        let scope = A2UICardScope(hostScope: hostA, sessionID: "thread", messageID: "m1", blockOrdinal: 0)
        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: scope)
        let runtime = try XCTUnwrap(formStore.runtime(for: scope))

        // 多选允许清空为空数组。
        runtime.setValue(.multi([]), forFieldID: "featuresPicker")
        // 单选拒绝非法选项。
        runtime.setValue(.single("nonexistent"), forFieldID: "frameworkPicker")

        XCTAssertEqual(runtime.valuesByFieldID["frameworkPicker"], .single("simulator"))
        XCTAssertEqual(runtime.valuesByFieldID["featuresPicker"], .multi([]))

        let summaries = try XCTUnwrap(runtime.buildSummaries(emptySelectionLabel: "None selected"))
        XCTAssertTrue(summaries.text.contains("Verification checks: None selected"))
        XCTAssertTrue(summaries.json.contains("\"featuresPicker\": []"))
    }

    func testFrozenSnapshotStaleDetectionAndSingleQuoteAppendPreservingDraftAndAttachments() throws {
        let sessionStore = makeStore(writable: true)
        let hostScope = sessionStore.appStore.activeHostScope
        let scope = A2UICardScope(hostScope: hostScope, sessionID: "thread", messageID: "msg-1", blockOrdinal: 0)
        let formStore = A2UIFormSessionStore()
        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: scope)
        let runtime = try XCTUnwrap(formStore.runtime(for: scope))

        let existingAttachment = CodexAppServerUserInput.image(url: "data:image/jpeg;base64,AA==", detail: .auto)
        let initialDraft = ComposerDraftSnapshot(
            text: "Keep existing text",
            attachments: [existingAttachment],
            voiceDraftNeedsReview: false
        )
        sessionStore.saveComposerDraft(initialDraft, for: .session("thread"))

        // 1. 打开预览并冻结快照，取消不改草稿。
        let cancelSnapshot = try XCTUnwrap(formStore.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let cancelSession = A2UIFrozenReviewSession(snapshot: cancelSnapshot)
        XCTAssertTrue(cancelSession.isCurrent(in: formStore, sessionStore: sessionStore))
        // 模拟取消：不调用 confirmAppend。
        XCTAssertEqual(sessionStore.composerDraft(for: .session("thread")), initialDraft)

        // 2. 编辑表单后，旧快照必须不可变且立即过期被拒绝。
        runtime.setValue(.single("device"), forFieldID: "frameworkPicker")
        XCTAssertTrue(cancelSnapshot.textSummary.contains("iOS Simulator"))
        XCTAssertFalse(cancelSession.isCurrent(in: formStore, sessionStore: sessionStore))
        XCTAssertThrowsError(
            try cancelSession.confirmAppend(asJSON: false, note: "", formStore: formStore, sessionStore: sessionStore)
        )
        XCTAssertEqual(sessionStore.composerDraft(for: .session("thread")), initialDraft)

        // 3. 重新打开预览后确认追加，保留原有草稿和附件；重复确认幂等仅追加一次；永不自动发送。
        let freshSnapshot = try XCTUnwrap(formStore.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let freshSession = A2UIFrozenReviewSession(snapshot: freshSnapshot)
        try freshSession.confirmAppend(
            asJSON: false,
            note: "Ship after smoke tests.",
            formStore: formStore,
            sessionStore: sessionStore
        )
        let afterFirstConfirm = sessionStore.composerDraft(for: .session("thread"))
        XCTAssertTrue(afterFirstConfirm.text.hasPrefix("Keep existing text\n\n"))
        XCTAssertTrue(afterFirstConfirm.text.contains("Target runtime: Physical iPad"))
        XCTAssertTrue(afterFirstConfirm.text.hasSuffix("\nShip after smoke tests."))
        XCTAssertEqual(afterFirstConfirm.attachments, [existingAttachment])
        XCTAssertTrue(sessionStore.conversationStore.messages(for: "thread").isEmpty)

        // 重复调用 confirmAppend 必须幂等不双写。
        try freshSession.confirmAppend(
            asJSON: false,
            note: "Ship after smoke tests.",
            formStore: formStore,
            sessionStore: sessionStore
        )
        XCTAssertEqual(sessionStore.composerDraft(for: .session("thread")), afterFirstConfirm)

        // 4. JSON 模式追加也完整保留现有文本与附件。
        let jsonSnapshot = try XCTUnwrap(formStore.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let jsonSession = A2UIFrozenReviewSession(snapshot: jsonSnapshot)
        try jsonSession.confirmAppend(asJSON: true, note: "", formStore: formStore, sessionStore: sessionStore)
        let afterJSONConfirm = sessionStore.composerDraft(for: .session("thread"))
        XCTAssertTrue(afterJSONConfirm.text.contains("\"frameworkPicker\": \"device\""))
        XCTAssertEqual(afterJSONConfirm.attachments, [existingAttachment])
    }

    func testJSONSummaryRoundTripsSliderValuesWithoutDisplayRounding() throws {
        let store = A2UIFormSessionStore()
        let scope = A2UICardScope(hostScope: hostA, sessionID: "thread", messageID: "m1", blockOrdinal: 0)
        let jsonl = makeSliderSurface(min: 0, max: 1e305, steps: 10, unit: "s", defaultValue: 1)
        store.load(jsonl: jsonl, for: scope)
        let runtime = try XCTUnwrap(store.runtime(for: scope))

        for value in [123.456789, 0.0000001, 1e304] {
            runtime.setValue(.number(value), forFieldID: "timeoutSlider")
            let json = try XCTUnwrap(runtime.buildSummaries()?.json)
            let decoded = try JSONDecoder().decode([String: Double].self, from: Data(json.utf8))
            XCTAssertEqual(decoded["timeoutSlider"], value)
        }
    }

    func testSmallSliderRetainsItsUpperBoundAndNonzeroText() throws {
        let store = A2UIFormSessionStore()
        let scope = A2UICardScope(hostScope: hostA, sessionID: "thread", messageID: "m1", blockOrdinal: 0)
        let jsonl = makeSliderSurface(min: 0, max: 0.0005, steps: 5000, unit: "s", defaultValue: 0)
        store.load(jsonl: jsonl, for: scope)
        let runtime = try XCTUnwrap(store.runtime(for: scope))
        runtime.setValue(.number(0.0000001), forFieldID: "timeoutSlider")
        XCTAssertEqual(runtime.buildSummaries()?.text, "Build timeout: 1e-07 s")
        runtime.surfaceViewModel.dataModel.set("/timeout", value: .number(0.0005))
        XCTAssertEqual(runtime.valuesByFieldID["timeoutSlider"], .number(0.0005))
    }

    func testPickerPreservesWhitespaceInOptionValuesFromDataModelThroughExport() throws {
        let store = A2UIFormSessionStore()
        let scope = A2UICardScope(hostScope: hostA, sessionID: "thread", messageID: "m1", blockOrdinal: 0)
        let jsonl = makeLaneSurface(defaultLane: "staging")
            .replacingOccurrences(of: "\"canary\"", with: "\" canary \"")
        store.load(jsonl: jsonl, for: scope)
        let runtime = try XCTUnwrap(store.runtime(for: scope))
        runtime.surfaceViewModel.dataModel.set("/deploy/lane", value: .array([.string(" canary ")]))

        XCTAssertEqual(runtime.valuesByFieldID["lanePicker"], .single(" canary "))
        let summaries = try XCTUnwrap(runtime.buildSummaries())
        XCTAssertEqual(summaries.text, "Release lane: Canary")
        let decoded = try JSONDecoder().decode([String: String].self, from: Data(summaries.json.utf8))
        XCTAssertEqual(decoded["lanePicker"], " canary ")
    }

    func testEvictionAndIdenticalReloadCannotReviveFrozenReview() throws {
        let sessionStore = makeStore(writable: true)
        let scope = A2UICardScope(
            hostScope: sessionStore.appStore.activeHostScope,
            sessionID: "thread",
            messageID: "msg-1",
            blockOrdinal: 0
        )
        let store = A2UIFormSessionStore()
        let jsonl = makeLaneSurface(defaultLane: "staging")
        store.load(jsonl: jsonl, for: scope)
        try XCTUnwrap(store.runtime(for: scope)).setValue(.single("prod"), forFieldID: "lanePicker")
        let snapshot = try XCTUnwrap(store.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let review = A2UIFrozenReviewSession(snapshot: snapshot)
        let initialDraft = sessionStore.composerDraft(for: .session("thread"))

        store.evict(scope: scope)
        store.load(jsonl: jsonl, for: scope)
        let runtime = try XCTUnwrap(store.runtime(for: scope))
        runtime.setValue(.single("canary"), forFieldID: "lanePicker")
        XCTAssertEqual(runtime.contentVersion, snapshot.contentVersion)
        XCTAssertEqual(runtime.editGeneration, snapshot.editGeneration)
        XCTAssertFalse(review.isCurrent(in: store, sessionStore: sessionStore))
        XCTAssertThrowsError(try review.confirmAppend(asJSON: true, note: "", formStore: store, sessionStore: sessionStore))
        XCTAssertEqual(sessionStore.composerDraft(for: .session("thread")), initialDraft)
        let fresh = try XCTUnwrap(store.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        XCTAssertTrue(store.isSnapshotCurrent(fresh, sessionStore: sessionStore))
        XCTAssertEqual(fresh.textSummary, "Release lane: Canary")
    }

    func testRedoReviewClearsStaleMessageWhenWriteAccessReturns() async throws {
        let (store, controller, scope, card, _) = try await loadRedoFixture(
            provider: "codex", writable: true, payload: Data("{}".utf8)
        )
        let destination = try XCTUnwrap(controller.redoDestination(for: card, in: scope, sessionStore: store))
        let review = A2UIRedoHTMLReviewSession(cardScope: card, conversationScope: scope, destination: destination)
        try await assertPermissionRecovery(
            in: A2UIRedoHTMLReviewSheetView(session: review, controller: controller), store: store
        )
    }

    func testFormReviewClearsStaleMessageWhenWriteAccessReturns() async throws {
        let store = makeStore(writable: true)
        let host = store.appStore.activeHostScope
        let card = A2UICardScope(hostScope: host, sessionID: "thread", messageID: "msg-1", blockOrdinal: 0)
        let forms = A2UIFormSessionStore()
        forms.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: card)
        let snapshot = try XCTUnwrap(forms.captureReviewSnapshot(for: card, sessionStore: store))
        let review = A2UIFrozenReviewSession(snapshot: snapshot)
        try await assertPermissionRecovery(in: A2UIReviewSheetView(session: review, formStore: forms), store: store) {
            // 只读期间其他卡片刷新，不应让这一张未编辑的快照永久失效。
            let other = A2UICardScope(hostScope: host, sessionID: "thread", messageID: "msg-2", blockOrdinal: 0)
            forms.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: other)
        }
    }

    func testStaleSnapshotRejectedAfterReloadEvictionSessionSwitchAndDisconnect() throws {
        let sessionStore = makeStore(writable: true)
        let hostScope = sessionStore.appStore.activeHostScope
        let scope = A2UICardScope(hostScope: hostScope, sessionID: "thread", messageID: "msg-1", blockOrdinal: 0)
        let formStore = A2UIFormSessionStore()
        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: scope)

        // Reload 改变 contentVersion
        let snapReload = try XCTUnwrap(formStore.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let sessionReload = A2UIFrozenReviewSession(snapshot: snapReload)
        formStore.load(jsonl: makeLaneSurface(surfaceID: "planOptions", defaultLane: "staging"), for: scope)
        XCTAssertFalse(sessionReload.isCurrent(in: formStore, sessionStore: sessionStore))
        XCTAssertThrowsError(try sessionReload.confirmAppend(asJSON: false, note: "", formStore: formStore, sessionStore: sessionStore))

        // 重载损坏载荷同样原子失败并使旧快照失效
        let snapCorrupt = try XCTUnwrap(formStore.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let sessionCorrupt = A2UIFrozenReviewSession(snapshot: snapCorrupt)
        let failedState = formStore.load(jsonl: "{broken", for: scope)
        if case .failed = failedState {
            // expected
        } else {
            XCTFail("Expected atomic failure on corrupted reload")
        }
        XCTAssertFalse(sessionCorrupt.isCurrent(in: formStore, sessionStore: sessionStore))
        XCTAssertThrowsError(try sessionCorrupt.confirmAppend(asJSON: false, note: "", formStore: formStore, sessionStore: sessionStore))

        // 缓存驱逐
        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: scope)
        let snapEvict = try XCTUnwrap(formStore.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let sessionEvict = A2UIFrozenReviewSession(snapshot: snapEvict)
        formStore.evict(scope: scope)
        XCTAssertFalse(sessionEvict.isCurrent(in: formStore, sessionStore: sessionStore))
        XCTAssertThrowsError(try sessionEvict.confirmAppend(asJSON: false, note: "", formStore: formStore, sessionStore: sessionStore))

        // 切换会话
        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: scope)
        let snapSwitch = try XCTUnwrap(formStore.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let sessionSwitch = A2UIFrozenReviewSession(snapshot: snapSwitch)
        sessionStore.selectedSessionID = "other-thread"
        XCTAssertFalse(sessionSwitch.isCurrent(in: formStore, sessionStore: sessionStore))
        XCTAssertThrowsError(try sessionSwitch.confirmAppend(asJSON: false, note: "", formStore: formStore, sessionStore: sessionStore))

        // 断连（connectionTermination）与只读会话
        sessionStore.selectedSessionID = "thread"
        let snapDisconnect = try XCTUnwrap(formStore.captureReviewSnapshot(for: scope, sessionStore: sessionStore))
        let sessionDisconnect = A2UIFrozenReviewSession(snapshot: snapDisconnect)
        sessionStore.connectionTermination = .credentialsInvalid
        XCTAssertFalse(sessionDisconnect.isCurrent(in: formStore, sessionStore: sessionStore))
        XCTAssertThrowsError(try sessionDisconnect.confirmAppend(asJSON: false, note: "", formStore: formStore, sessionStore: sessionStore))

        let readOnlyStore = makeStore(writable: false)
        let readOnlyScope = A2UICardScope(
            hostScope: readOnlyStore.appStore.activeHostScope,
            sessionID: "thread",
            messageID: "msg-1",
            blockOrdinal: 0
        )
        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: readOnlyScope)
        XCTAssertNil(formStore.captureReviewSnapshot(for: readOnlyScope, sessionStore: readOnlyStore))
    }

    func testRedoDestinationRequiresMalformedCardAuthorizedWritableSessionAndIdleState() async throws {
        let malformed = Data("{\"version\":\"1.0\",\"createSurface\":{\"surfaceId\":\"bad\",\"components\":[]}}".utf8)
        let unsupported = Data(
            A2UIP0Prompt.writableExampleJSONL
                .replacingOccurrences(of: "\"Slider\"", with: "\"Button\"")
                .utf8
        )
        let oversized = Data(repeating: 0x78, count: A2UIFormLimits.maxPayloadBytes + 1)
        let valid = Data(A2UIP0Prompt.writableExampleJSONL.utf8)

        let cases: [(Data, Bool, Bool)] = [
            (malformed, true, true),
            (unsupported, true, true),
            (malformed, false, false),
            (oversized, true, false),
            (valid, true, false),
        ]
        for (payload, writable, expected) in cases {
            let (store, controller, scope, cardScope, _) = try await loadRedoFixture(
                provider: "codex",
                writable: writable,
                payload: payload
            )
            XCTAssertEqual(
                controller.redoDestination(for: cardScope, in: scope, sessionStore: store) != nil,
                expected
            )
        }
    }

    func testRedoReviewAppendsOnceWithoutUntrustedDataAcrossProviders() async throws {
        let payload = Data("<script>privateContent()</script>".utf8)
        let existingDraft = ComposerDraftSnapshot(
            text: "Keep me",
            attachments: [.image(url: "data:image/jpeg;base64,AA==", detail: .auto)],
            voiceDraftNeedsReview: false
        )

        for provider in ["codex", "claude", "agy"] {
            let (store, controller, scope, cardScope, descriptor) = try await loadRedoFixture(
                provider: provider,
                writable: true,
                payload: payload
            )
            let draftScope = ComposerDraftScopeKey.session(descriptor.sessionID)
            store.saveComposerDraft(existingDraft, for: draftScope)

            let destination = try XCTUnwrap(
                controller.redoDestination(for: cardScope, in: scope, sessionStore: store)
            )
            let review = A2UIRedoHTMLReviewSession(
                cardScope: cardScope,
                conversationScope: scope,
                destination: destination
            )
            XCTAssertEqual(review.prompt, A2UIP0Prompt.redoHTMLPrompt())
            XCTAssertFalse(review.prompt.contains(descriptor.displayName))
            XCTAssertFalse(review.prompt.contains("privateContent"))
            XCTAssertEqual(store.composerDraft(for: draftScope), existingDraft)

            for _ in 0..<2 {
                try review.confirmAppend(in: controller, sessionStore: store)
            }
            let result = store.composerDraft(for: draftScope)
            XCTAssertEqual(result.text, "Keep me\n\n" + review.prompt)
            XCTAssertEqual(result.attachments, existingDraft.attachments)
        }
    }

    func testRedoReviewExpiresOnSessionSelectionSocketCredentialOrControllerReset() async throws {
        let invalidate: [(SessionStore, A2UIConversationController) -> Void] = [
            { store, _ in store.selectedSessionID = "another-session" },
            { store, _ in _ = store.reserveSelectionIntent() },
            { store, _ in store.webSocketConnectionGeneration += 1 },
            { store, _ in
                let before = store.appStore.credentialLifecycleGeneration
                store.appStore.endpoint = "https://host.invalid"
                store.appStore.token = "tok"
                store.appStore.suspendCredentialsForBackground()
                XCTAssertNotEqual(store.appStore.credentialLifecycleGeneration, before)
            },
            { _, controller in controller.reset(for: nil) },
        ]
        for mutate in invalidate {
            let (store, controller, scope, cardScope, descriptor) = try await loadRedoFixture(
                provider: "codex",
                writable: true,
                payload: Data("{}".utf8)
            )
            let destination = try XCTUnwrap(
                controller.redoDestination(for: cardScope, in: scope, sessionStore: store)
            )
            let review = A2UIRedoHTMLReviewSession(
                cardScope: cardScope,
                conversationScope: scope,
                destination: destination
            )
            mutate(store, controller)
            XCTAssertFalse(review.isCurrent(in: controller, sessionStore: store))
            XCTAssertThrowsError(try review.confirmAppend(in: controller, sessionStore: store))
            XCTAssertTrue(store.composerDraft(for: .session(descriptor.sessionID)).isEmpty)
        }
    }
}

private extension A2UIFormStateAndReviewTests {
    func assertPermissionRecovery<Content: View>(
        in view: Content, store: SessionStore, whileReadOnly: () -> Void = {}
    ) async throws {
        let original = try XCTUnwrap(store.sessions.first)
        let draft = ComposerDraftSnapshot(text: "Keep me", attachments: [], voiceDraftNeedsReview: false)
        store.saveComposerDraft(draft, for: .session(original.id))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = view.environmentObject(store).environmentObject(ThemeStore()).environment(\.accessibilityEnabled, true)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        func element(_ name: String) -> NSObject? {
            findAccessibilityElement(identifier: "a2ui.review.\(name)", in: window)
        }

        try await A2UIIntegrationTests.waitUntil {
            element("summary") != nil && element("append")?.accessibilityTraits.contains(.notEnabled) == false
        }
        var readOnly = original
        readOnly.canAcceptDirectInput = false
        store.sessions = [readOnly]
        whileReadOnly()
        try await A2UIIntegrationTests.waitUntil {
            element("staleError") != nil && element("append")?.accessibilityTraits.contains(.notEnabled) == true
        }
        XCTAssertEqual(store.composerDraft(for: .session(original.id)), draft)

        store.sessions = [original]
        try await A2UIIntegrationTests.waitUntil {
            element("staleError") == nil && element("append")?.accessibilityTraits.contains(.notEnabled) == false
        }
        XCTAssertNotNil(element("summary"))
        XCTAssertNil(element("error"))
        XCTAssertEqual(store.composerDraft(for: .session(original.id)), draft)
    }

    func assertSemanticConflict(
        oldJSONL: String,
        editFieldID: String,
        editValue: A2UIFieldValue,
        newJSONL: String,
        expectedReason: A2UISemanticConflictReason,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let formStore = A2UIFormSessionStore()
        let scope = A2UICardScope(hostScope: hostA, sessionID: "thread", messageID: "m1", blockOrdinal: 0)
        formStore.load(jsonl: oldJSONL, for: scope)
        let runtime = try XCTUnwrap(formStore.runtime(for: scope), file: file, line: line)
        runtime.setValue(editValue, forFieldID: editFieldID)

        formStore.load(jsonl: newJSONL, for: scope)
        XCTAssertEqual(runtime.conflicts.count, 1, file: file, line: line)
        guard let conflict = runtime.conflicts.first,
              case .semanticChanged(let reason, _, _) = conflict.kind else {
            return XCTFail("Expected semanticChanged conflict for \(expectedReason)", file: file, line: line)
        }
        XCTAssertEqual(reason, expectedReason, file: file, line: line)
        XCTAssertNil(runtime.buildSummaries(), file: file, line: line)

        runtime.acceptSemanticConflict(fieldID: conflict.fieldID)
        XCTAssertTrue(runtime.conflicts.isEmpty, file: file, line: line)
    }

    func makeLaneSurface(
        surfaceID: String = "s1",
        label: String = "Release lane",
        defaultLane: String
    ) -> String {
        """
        {"version":"1.0","createSurface":{"surfaceId":"\(surfaceID)","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["lanePicker"]},{"id":"lanePicker","component":"ChoicePicker","label":"\(label)","variant":"mutuallyExclusive","options":[{"label":"Staging","value":"staging"},{"label":"Canary","value":"canary"},{"label":"Prod","value":"prod"}],"value":{"@path":"/deploy/lane"}}],"dataModel":{"deploy":{"lane":["\(defaultLane)"]}}}}
        """
    }

    func makeSliderSurface(
        min: Double,
        max: Double,
        steps: Int,
        unit: String,
        defaultValue: Double
    ) -> String {
        """
        {"version":"1.0","createSurface":{"surfaceId":"s1","catalogId":"\(basicCatalogURI)","components":[{"id":"root","component":"Column","children":["timeoutSlider"]},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":\(min),"max":\(max),"steps":\(steps),"value":{"@path":"/timeout"},"@metadata":{"extensions":{"unit":"\(unit)"}}}],"dataModel":{"timeout":\(defaultValue)}}}
        """
    }

    func makeStore(writable: Bool) -> SessionStore {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let date = Date(timeIntervalSince1970: 1)
        let session = AgentSession(
            id: "thread",
            projectID: "project",
            project: "Demo",
            dir: "/project",
            title: "A2UI Test",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "thread",
            createdAt: date,
            updatedAt: date,
            canAcceptDirectInput: writable
        )
        store.sessions = [session]
        store.selectedProjectID = "project"
        store.selectedSessionID = "thread"
        return store
    }

    func loadRedoFixture(
        provider: String,
        writable: Bool,
        payload: Data
    ) async throws -> (
        SessionStore,
        A2UIConversationController,
        A2UIConversationScope,
        A2UICardScope,
        A2UIArtifactDescriptor
    ) {
        let mockClient = A2UIStubSessionAPIClient()
        let (_, store, session) = A2UIIntegrationTests.makeStores(
            provider: provider,
            negotiated: true,
            apiClient: mockClient
        )
        if !writable {
            var readOnlySession = session
            readOnlySession.canAcceptDirectInput = false
            store.sessions = [readOnlySession]
        }
        let item = try XCTUnwrap(HTMLArtifact.Item(turnID: "turn-1", itemID: "item-1"))
        let descriptor = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: item,
            blockID: "0123456789abcdef0123456789abcdef",
            anchor: 0,
            relativePath: "plans/secret.a2ui.jsonl"
        )
        store.applyA2UIArtifactEvent(.granted(runtimeProvider: provider, descriptors: [descriptor]))
        let controller = A2UIConversationController()
        let scope = store.a2uiConversationScope
        let cardScope = controller.cardScope(for: descriptor, messageID: "msg-1", in: scope)
        mockClient.nextReadHandler = { _, _, _, _, _ in
            .loaded(data: payload, contentVersion: A2UIFormValidator.sha256Hex(of: payload))
        }
        controller.open(descriptor, messageID: "msg-1", in: scope, sessionStore: store, automatic: false)
        try await A2UIIntegrationTests.waitUntil {
            switch controller.state(for: cardScope, in: scope) {
            case .ready, .validationFailed, .fetchFailed:
                return true
            case .collapsed, .loading:
                return false
            }
        }
        return (store, controller, scope, cardScope, descriptor)
    }
}
