import A2UICore
import A2UISwiftUI
import BasicCatalog
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class A2UIVisualTests: XCTestCase {
    private typealias Object = [String: Any]

    private func makeJSONL(_ components: [Object], data: Object = [:], surfaceID: String = "visualTest") -> String {
        let message: Object = [
            "version": "1.0",
            "createSurface": [
                "surfaceId": surfaceID,
                "catalogId": V10BasicCatalog.catalogURI,
                "components": components,
                "dataModel": data,
            ],
        ]
        let bytes = try! JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes, .sortedKeys])
        return String(decoding: bytes, as: UTF8.self)
    }

    private func visual(_ id: String, _ name: String, _ props: Object) -> Object {
        props.merging(["id": id, "component": name, "@catalogId": A2UIVisualSchema.catalogID]) { _, new in new }
    }

    private func makeScope(_ ordinal: Int = 0) -> A2UICardScope {
        A2UICardScope(
            hostScope: HostScope(profileID: "test-host", installationID: "test-inst", generation: 1),
            sessionID: "visual-session",
            messageID: "visual-message",
            blockOrdinal: ordinal
        )
    }

    private func loadAsset(_ name: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MimiRemoteTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // MimiRemote
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
        let url = root.appendingPathComponent("docs/design/assets/gh-1604/\(name)")
        return try Data(contentsOf: url)
    }

    // MARK: - Repo Assets & Built-in Examples

    func testRepositoryAssetsAndBuiltInExamplesPassStrictDualCatalogValidation() throws {
        let sceneData = try loadAsset("scene.a2ui.jsonl")
        let progressData = try loadAsset("progress.a2ui.jsonl")

        let sceneDoc = try A2UIFormValidator.validate(data: sceneData)
        XCTAssertEqual(sceneDoc.visuals.illustrations.count, 1)
        XCTAssertEqual(sceneDoc.visuals.rings.count, 1)
        XCTAssertEqual(sceneDoc.visuals.presets.count, 1)
        XCTAssertEqual(sceneDoc.visuals.conditionals.count, 1)
        XCTAssertEqual(sceneDoc.visuals.rings["dial"]?.tint, 0x23534A)
        XCTAssertEqual(sceneDoc.fields.map(\.id), ["plan", "clock"])

        let progressDoc = try A2UIFormValidator.validate(data: progressData)
        XCTAssertEqual(progressDoc.visuals.illustrations.count, 1)
        XCTAssertEqual(progressDoc.visuals.rings.count, 1)
        XCTAssertEqual(progressDoc.visuals.presets.count, 1)
        XCTAssertEqual(progressDoc.fields.map(\.id), ["checks"])

        let focusDoc = try A2UIFormValidator.validate(jsonl: A2UIVisualExamples.focus)
        let focusLive = try A2UIFormValidator.instantiateLiveSurface(from: focusDoc)
        XCTAssertEqual(focusLive.surface.surfaceID, "focus")

        let progressExampleDoc = try A2UIFormValidator.validate(jsonl: A2UIVisualExamples.progress)
        let progressLive = try A2UIFormValidator.instantiateLiveSurface(from: progressExampleDoc)
        XCTAssertEqual(progressLive.surface.surfaceID, "review")
    }

    // MARK: - Countdown State Machine

    func testCountdownMonotonicTransitionsAndSnapshotFreeze() {
        let start = A2UICountdown.Instant.now
        var clock = A2UICountdown(seconds: 900)
        XCTAssertTrue(clock.isReady)
        XCTAssertEqual(clock.reading(at: start).phase, .ready)
        XCTAssertEqual(clock.reading(at: start).time, "15:00")
        XCTAssertNil(clock.nextChange(after: start))

        clock.toggle(at: start)
        XCTAssertFalse(clock.isReady)
        XCTAssertEqual(clock.reading(at: start).phase, .running)
        let afterTwo = start.advanced(by: .milliseconds(1_500))
        XCTAssertEqual(clock.reading(at: afterTwo).remaining, 899)
        XCTAssertEqual(clock.reading(at: afterTwo).time, "14:59")

        clock.toggle(at: afterTwo)
        XCTAssertEqual(clock.reading(at: afterTwo).phase, .paused)
        let frozen = clock.snapshot(at: afterTwo)
        let muchLater = afterTwo.advanced(by: .seconds(600))
        XCTAssertEqual(frozen.reading(at: muchLater), clock.reading(at: afterTwo))

        clock.toggle(at: muchLater)
        XCTAssertEqual(clock.reading(at: muchLater).phase, .running)
        let expired = muchLater.advanced(by: .seconds(900))
        XCTAssertEqual(clock.reading(at: expired).phase, .finished)
        XCTAssertEqual(clock.reading(at: expired).remaining, 0)
        XCTAssertNil(clock.nextChange(after: expired, phaseOnly: true))
    }

    // MARK: - ProgressRing Bindings

    func testProgressRingSupportsSingleSelectDecimalPercentAndMultiSelectRatio() throws {
        let singlePercent = makeJSONL([
            ["id": "root", "component": "Column", "children": ["ring", "choice"]],
            visual("ring", "ProgressRing", ["label": "Done", "source": "choice"]),
            [
                "id": "choice",
                "component": "ChoicePicker",
                "label": "Completion",
                "variant": "mutuallyExclusive",
                "options": [
                    ["label": "Quarter", "value": "25%"],
                    ["label": "Three quarters", "value": "75%"],
                ],
                "value": ["@path": "/done"],
            ],
        ], data: ["done": ["25%"]])
        let store = A2UIFormSessionStore()
        let scope = makeScope(1)
        guard case .ready(let runtime) = store.load(jsonl: singlePercent, for: scope) else {
            return XCTFail("Expected single-select percent ProgressRing to validate")
        }
        let ring = try XCTUnwrap(runtime.document.visuals.rings["ring"])
        XCTAssertNil(ring.tint)
        XCTAssertEqual(runtime.visibleRingsByFieldID, ["choice": ring])
        XCTAssertEqual(runtime.fraction(for: ring) ?? -1, 0.25, accuracy: 1e-6)
        runtime.setValue(.single("75%"), forFieldID: "choice")
        XCTAssertEqual(runtime.fraction(for: ring) ?? -1, 0.75, accuracy: 1e-6)

        let multi = makeJSONL([
            ["id": "root", "component": "Column", "children": ["ring", "checks"]],
            visual("ring", "ProgressRing", ["label": "Items", "source": "checks", "tint": "#B3583B"]),
            [
                "id": "checks",
                "component": "ChoicePicker",
                "label": "Checklist",
                "variant": "multipleSelection",
                "options": [
                    ["label": "A", "value": "a"],
                    ["label": "B", "value": "b"],
                    ["label": "C", "value": "c"],
                    ["label": "D", "value": "d"],
                ],
                "value": ["@path": "/checks"],
            ],
        ], data: ["checks": ["a", "b", "c"]])
        let multiScope = makeScope(2)
        guard case .ready(let multiRuntime) = store.load(jsonl: multi, for: multiScope) else {
            return XCTFail("Expected multi-select ProgressRing to validate")
        }
        let multiRing = try XCTUnwrap(multiRuntime.document.visuals.rings["ring"])
        XCTAssertEqual(multiRuntime.visibleRingsByFieldID["checks"]?.tint, 0xB3583B)
        XCTAssertEqual(multiRuntime.fraction(for: multiRing) ?? -1, 0.75, accuracy: 1e-6)
        XCTAssertEqual(A2UIProgressRing.choiceFraction("0.5"), 0.5)
        XCTAssertEqual(A2UIProgressRing.choiceFraction("100%"), 1.0)
        XCTAssertNil(A2UIProgressRing.choiceFraction("101%"))
        XCTAssertNil(A2UIProgressRing.choiceFraction(".5"))
    }

    func testVisibleRingTintFollowsSourceAcrossBranchesCardsAndReloads() throws {
        let scene = makeJSONL([
            ["id": "root", "component": "Column", "children": ["fixed", "branch", "choice", "alternate", "slider", "quick"]],
            visual("fixed", "ProgressRing", ["label": "Fixed", "value": 0.5, "tint": "#FF0000"]),
            visual("branch", "Conditional", ["source": "choice", "equals": "25%", "child": "image", "otherwise": "clay"]),
            visual("image", "Illustration", ["label": "Sky", "gradient": ["#FFFFFF", "#FFCCAA"], "child": "pine"]),
            visual("pine", "ProgressRing", ["label": "Pine", "source": "choice", "tint": "#23534A"]),
            visual("clay", "ProgressRing", ["label": "Clay", "source": "choice", "tint": "#B3583B"]),
            [
                "id": "choice", "component": "ChoicePicker", "variant": "mutuallyExclusive", "displayStyle": "chips",
                "label": "Completion", "value": ["@path": "/done"],
                "options": ["25%", "50%", "75%", "100%"].map { ["label": $0, "value": $0] },
            ],
            visual("alternate", "ProgressRing", ["label": "Second", "source": "choice", "tint": "#FFFFFF"]),
            ["id": "slider", "component": "Slider", "label": "Quantity", "min": 0, "max": 10, "value": ["@path": "/n"]],
            visual("quick", "Presets", ["target": "slider", "values": [2, 5]]),
        ], data: ["done": ["25%"], "n": 2])
        let store = A2UIFormSessionStore()
        store.load(jsonl: scene, for: makeScope(1))
        store.load(jsonl: scene, for: makeScope(2))
        let first = try XCTUnwrap(store.runtime(for: makeScope(1)))
        let second = try XCTUnwrap(store.runtime(for: makeScope(2)))
        XCTAssertEqual(first.visibleRingsByFieldID.mapValues(\.label), ["choice": "Pine"])
        first.setValue(.single("75%"), forFieldID: "choice")
        first.applyPreset(5, for: "slider")
        XCTAssertEqual(first.visibleRingsByFieldID["choice"]?.tint, 0xB3583B)
        XCTAssertNil(first.visibleRingsByFieldID["slider"])
        XCTAssertEqual(second.visibleRingsByFieldID["choice"]?.tint, 0x23534A)
        XCTAssertEqual(second.valuesByFieldID["choice"], .single("25%"))

        let before = try XCTUnwrap(first.buildSummaries())
        store.load(jsonl: scene.replacingOccurrences(of: "#B3583B", with: "#20574D"), for: makeScope(1))
        XCTAssertTrue(first.conflicts.isEmpty)
        XCTAssertEqual(first.visibleRingsByFieldID["choice"]?.tint, 0x20574D)
        XCTAssertEqual(first.valuesByFieldID["choice"], .single("75%"))
        XCTAssertEqual(first.surfaceViewModel.dataModel.get("/done"), .array([.string("75%")]))
        XCTAssertEqual(first.buildSummaries()?.json, before.json)
        XCTAssertEqual(first.buildSummaries()?.text, before.text)
        first.resetToDefaults()
        XCTAssertEqual(first.visibleRingsByFieldID["choice"]?.tint, 0x23534A)
    }

    func testRejectsNonRGBTintWithoutWeakeningVisualSchema() {
        let invalid: [Any] = ["#ABC", "#00000000", "systemBlue", "#GG0000", 123456, NSNull(), ["@path": "/color"]]
        for tint in invalid {
            let jsonl = makeJSONL([
                ["id": "root", "component": "Column", "children": ["dial"]],
                visual("dial", "ProgressRing", ["label": "Done", "value": 0.5, "tint": tint]),
            ])
            XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: jsonl))
        }
    }

    // MARK: - Presets & Conditional Validation

    func testPresetsAcceptOptionalLiteralAndPathLabelsAndBlockRunningCountdown() throws {
        let withPathLabel = makeJSONL([
            ["id": "root", "component": "Column", "children": ["clock", "quick"]],
            visual("clock", "Countdown", ["label": "Timer", "unit": "minutes", "value": ["@path": "/m"]]),
            visual("quick", "Presets", ["target": "clock", "label": ["@path": "/presetLabel"], "values": [15, 25]]),
        ], data: ["m": 25, "presetLabel": "Quick durations"])
        let store = A2UIFormSessionStore()
        let scope = makeScope(3)
        guard case .ready(let runtime) = store.load(jsonl: withPathLabel, for: scope) else {
            return XCTFail("Expected Presets with @path label to validate")
        }
        XCTAssertEqual(runtime.document.visuals.presets["quick"]?.label, "Quick durations")

        runtime.toggleClock("clock")
        runtime.applyPreset(15, for: "clock")
        XCTAssertEqual(runtime.valuesByFieldID["clock"], .number(25))

        runtime.resetClock("clock")
        runtime.applyPreset(15, for: "clock")
        XCTAssertEqual(runtime.valuesByFieldID["clock"], .number(15))
    }

    func testValidationRejectsMissingCatalogHiddenInputsAndInvalidShapes() {
        let missingCatalog = makeJSONL([
            ["id": "root", "component": "Column", "children": ["sky"]],
            ["id": "sky", "component": "Illustration", "label": "Sky", "gradient": ["#000000", "#FFFFFF"]],
        ])
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: missingCatalog))

        let hiddenInput = makeJSONL([
            ["id": "root", "component": "Column", "children": ["plan", "branch"]],
            [
                "id": "plan",
                "component": "ChoicePicker",
                "label": "Plan",
                "variant": "mutuallyExclusive",
                "options": [["label": "A", "value": "a"], ["label": "B", "value": "b"]],
                "value": ["@path": "/plan"],
            ],
            visual("branch", "Conditional", ["source": "plan", "equals": "b", "child": "hiddenSlider"]),
            ["id": "hiddenSlider", "component": "Slider", "label": "Hidden", "min": 0, "max": 10, "value": ["@path": "/x"]],
        ], data: ["plan": ["a"], "x": 5])
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: hiddenInput))

        let badPolygon = makeJSONL([
            ["id": "root", "component": "Column", "children": ["sky"]],
            visual("sky", "Illustration", [
                "label": "Sky",
                "gradient": ["#112233", "#445566"],
                "layers": [["polygon": [0, 0, 100, 0, 100], "fill": "#FFFFFF"]],
            ]),
        ])
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: badPolygon))

        let badPresetStep = makeJSONL([
            ["id": "root", "component": "Column", "children": ["s", "p"]],
            ["id": "s", "component": "Slider", "label": "Steps", "min": 0, "max": 10, "steps": 2, "value": ["@path": "/s"]],
            visual("p", "Presets", ["target": "s", "values": [3, 5]]),
        ], data: ["s": 5])
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: badPresetStep))

        let literalCountdown = makeJSONL([
            ["id": "root", "component": "Column", "children": ["c"]],
            visual("c", "Countdown", ["label": "Timer", "unit": "minutes", "value": 15]),
        ])
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: literalCountdown))
    }

    // MARK: - Reload & Frozen Review Snapshots

    func testReloadPreservesRunningClockAndUnitChangeRaisesConflict() throws {
        let base = makeJSONL([
            ["id": "root", "component": "Column", "children": ["sky", "clock"]],
            visual("sky", "Illustration", ["label": "Sky", "gradient": ["#F1D9BC", "#FFEDCB"]]),
            visual("clock", "Countdown", ["label": "Focus", "unit": "minutes", "value": ["@path": "/m"]]),
        ], data: ["m": 25])
        let recolored = base.replacingOccurrences(of: "#F1D9BC", with: "#B7C7E8")
        let changedUnit = makeJSONL([
            ["id": "root", "component": "Column", "children": ["sky", "clock"]],
            visual("sky", "Illustration", ["label": "Sky", "gradient": ["#B7C7E8", "#FFEDCB"]]),
            visual("clock", "Countdown", ["label": "Focus", "unit": "seconds", "value": ["@path": "/m"]]),
        ], data: ["m": 25])

        let store = A2UIFormSessionStore()
        let scope = makeScope(4)
        guard case .ready(let runtime) = store.load(jsonl: base, for: scope) else {
            return XCTFail("Expected base countdown scene to load")
        }
        runtime.toggleClock("clock")
        XCTAssertEqual(runtime.countdown(for: "clock")?.reading(at: .now).phase, .running)

        store.load(jsonl: recolored, for: scope)
        XCTAssertTrue(runtime.conflicts.isEmpty)
        XCTAssertEqual(runtime.countdown(for: "clock")?.reading(at: .now).phase, .running)

        store.load(jsonl: changedUnit, for: scope)
        XCTAssertEqual(runtime.conflicts.count, 1)
        if case .semanticChanged(let reason, _, _) = runtime.conflicts.first?.kind {
            XCTAssertEqual(reason, .scaleOrUnitChanged)
        } else {
            XCTFail("Expected scaleOrUnitChanged conflict when unit changes")
        }
    }

    func testFrozenCountdownSummarySurvivesNaturalTickButInvalidatesOnToggleOrReset() throws {
        let doc = try A2UIFormValidator.validate(jsonl: A2UIVisualExamples.focus)
        let instantiated = try A2UIFormValidator.instantiateLiveSurface(from: doc)
        let runtime = A2UICardRuntime(
            scope: makeScope(5),
            document: doc,
            processor: instantiated.processor,
            surfaceViewModel: instantiated.surface,
            onMutation: {}
        )
        runtime.setValue(.single("b"), forFieldID: "plan")
        runtime.applyPreset(15, for: "clock")
        let t0 = A2UICountdown.Instant.now
        runtime.toggleClock("clock", at: t0)
        let generationBefore = runtime.editGeneration
        let summaryAtT0 = try XCTUnwrap(runtime.buildSummaries(at: t0))
        let summaryAtT7 = try XCTUnwrap(runtime.buildSummaries(at: t0.advanced(by: .seconds(7))))

        XCTAssertNotEqual(summaryAtT0.text, summaryAtT7.text)
        XCTAssertEqual(runtime.editGeneration, generationBefore)

        runtime.resetClock("clock")
        XCTAssertGreaterThan(runtime.editGeneration, generationBefore)
    }

    func testDefaultConflictKeepMinePreservesCountdownAndUseDefaultResetsClock() throws {
        let base = makeJSONL([
            ["id": "root", "component": "Column", "children": ["clock"]],
            visual("clock", "Countdown", ["label": "Focus", "unit": "minutes", "value": ["@path": "/m"]]),
        ], data: ["m": 25])
        let changedDefault = makeJSONL([
            ["id": "root", "component": "Column", "children": ["clock"]],
            visual("clock", "Countdown", ["label": "Focus", "unit": "minutes", "value": ["@path": "/m"]]),
        ], data: ["m": 30])

        let store = A2UIFormSessionStore()

        // 1. 运行中倒计时遇到默认值变更冲突：选择「保留我的修改」继续保持运行态与已流逝进度。
        let keepRunningScope = makeScope(6)
        guard case .ready(let keepRunningRuntime) = store.load(jsonl: base, for: keepRunningScope) else {
            return XCTFail("Expected countdown scene to load")
        }
        let t0 = A2UICountdown.Instant.now
        keepRunningRuntime.toggleClock("clock", at: t0)
        store.load(jsonl: changedDefault, for: keepRunningScope)
        XCTAssertEqual(keepRunningRuntime.conflicts.count, 1)
        if case .defaultChanged = keepRunningRuntime.conflicts.first?.kind {} else {
            return XCTFail("Expected defaultChanged conflict when default duration changes")
        }
        keepRunningRuntime.resolveDefaultConflict(fieldID: "clock", keepUserEdit: true)
        XCTAssertTrue(keepRunningRuntime.conflicts.isEmpty)
        XCTAssertEqual(keepRunningRuntime.valuesByFieldID["clock"], .number(25))
        let runningReading = try XCTUnwrap(keepRunningRuntime.countdown(for: "clock")).reading(at: t0.advanced(by: .seconds(5)))
        XCTAssertEqual(runningReading.phase, .running)
        XCTAssertEqual(runningReading.remaining, 25 * 60 - 5)

        // 2. 暂停中倒计时遇到默认值变更冲突：选择「保留我的修改」保留暂停态与精确剩余秒数。
        let keepPausedScope = makeScope(7)
        guard case .ready(let keepPausedRuntime) = store.load(jsonl: base, for: keepPausedScope) else {
            return XCTFail("Expected countdown scene to load")
        }
        keepPausedRuntime.toggleClock("clock", at: t0)
        keepPausedRuntime.toggleClock("clock", at: t0.advanced(by: .seconds(12)))
        store.load(jsonl: changedDefault, for: keepPausedScope)
        keepPausedRuntime.resolveDefaultConflict(fieldID: "clock", keepUserEdit: true)
        let pausedReading = try XCTUnwrap(keepPausedRuntime.countdown(for: "clock")).reading(at: t0.advanced(by: .seconds(120)))
        XCTAssertEqual(pausedReading.phase, .paused)
        XCTAssertEqual(pausedReading.remaining, 25 * 60 - 12)

        // 3. 选择「采用新默认」丢弃旧时钟并切换至新默认值（30 分钟就绪态）。
        let useDefaultScope = makeScope(8)
        guard case .ready(let useDefaultRuntime) = store.load(jsonl: base, for: useDefaultScope) else {
            return XCTFail("Expected countdown scene to load")
        }
        useDefaultRuntime.toggleClock("clock", at: t0)
        store.load(jsonl: changedDefault, for: useDefaultScope)
        useDefaultRuntime.resolveDefaultConflict(fieldID: "clock", keepUserEdit: false)
        XCTAssertTrue(useDefaultRuntime.conflicts.isEmpty)
        XCTAssertEqual(useDefaultRuntime.valuesByFieldID["clock"], .number(30))
        let resetReading = try XCTUnwrap(useDefaultRuntime.countdown(for: "clock")).reading(at: t0.advanced(by: .seconds(5)))
        XCTAssertEqual(resetReading.phase, .ready)
        XCTAssertEqual(resetReading.remaining, 30 * 60)
    }

    func testStandaloneProgressRingHasReadableLayoutHeight() throws {
        let standalone = makeJSONL([
            ["id": "root", "component": "Column", "children": ["ring"]],
            visual("ring", "ProgressRing", ["label": "Done", "value": 0.6]),
        ])
        let store = A2UIFormSessionStore()
        let scope = makeScope(9)
        guard case .ready(let runtime) = store.load(jsonl: standalone, for: scope) else {
            return XCTFail("Expected standalone ProgressRing document to validate")
        }
        let surfaceHost = UIHostingController(
            rootView: Surface(
                viewModel: runtime.surfaceViewModel,
                catalogs: [A2UIMimiCatalog.catalog, A2UIMimiVisualCatalog.catalog],
                defaultCatalogID: V10BasicCatalog.catalogURI
            )
            .environment(\.a2uiCardRuntime, runtime)
            .environmentObject(ThemeStore())
        )
        let fitted = surfaceHost.sizeThatFits(in: CGSize(width: 390, height: UIView.layoutFittingExpandedSize.height))
        XCTAssertGreaterThanOrEqual(fitted.height, 120)
    }
}
