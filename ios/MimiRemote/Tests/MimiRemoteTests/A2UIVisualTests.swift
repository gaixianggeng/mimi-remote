import XCTest
@testable import MimiRemote

final class A2UIVisualTests: XCTestCase {
    private typealias Object = A2UIDocument.Object
    private let start = ContinuousClock.Instant.now
    private let catalog = A2UIDocument.visualCatalog

    private func surface(_ document: String) throws -> A2UISurface {
        let value = try A2UIDocument.decode(Data(document.utf8))
        return try XCTUnwrap(value)
    }

    private func edited(_ id: String, in source: String = A2UIVisualExamples.focus,
                        _ edit: (inout Object) -> Void) throws -> String {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(source.utf8)) as? Object)
        var payload = try XCTUnwrap(root["createSurface"] as? Object)
        var nodes = try XCTUnwrap(payload["components"] as? [Object])
        let index = try XCTUnwrap(nodes.firstIndex { $0["id"] as? String == id })
        edit(&nodes[index])
        payload["components"] = nodes
        root["createSurface"] = payload
        return try String(decoding: JSONSerialization.data(withJSONObject: root), as: UTF8.self)
    }

    private func field(_ name: String, _ form: A2UIForm) throws -> A2UISurface.Field {
        try XCTUnwrap(form.surface.fields.first { $0.id == name })
    }

    private func updated(_ minutes: Int) throws -> A2UISurface {
        let message = #"{"version":"1.0","updateDataModel":{"surfaceId":"focus","path":"/minutes","value":\#(minutes)}}"#
        return try surface(A2UIVisualExamples.focus + "\n" + message)
    }

    #if targetEnvironment(simulator) || targetEnvironment(macCatalyst)
    func testPublishedExamplesCoverTheLocalCatalogAndMatchTheComposerExamples() throws {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let assets = root.appendingPathComponent("docs/design/assets/gh-1604")
        let manifest = try Data(contentsOf: assets.appendingPathComponent("catalog.json"))
        let definition = try XCTUnwrap(JSONSerialization.jsonObject(with: manifest) as? Object)
        XCTAssertEqual(definition["catalogId"] as? String, catalog)
        XCTAssertEqual(definition["protocolVersion"] as? String, "1.0")
        let available = try XCTUnwrap(definition["components"] as? Object)
        var seen = Set<String>()
        for (name, example) in [("scene", A2UIVisualExamples.focus), ("progress", A2UIVisualExamples.progress)] {
            let bytes = try Data(contentsOf: assets.appendingPathComponent(name + ".a2ui.jsonl"))
            let published = try XCTUnwrap(A2UIDocument.decode(bytes))
            let local = try surface(example)
            XCTAssertEqual(Set(published.nodes.keys), Set(local.nodes.keys))
            XCTAssertEqual(published.cover?.layers, local.cover?.layers)
            XCTAssertEqual(published.fields.map(\.initial), local.fields.map(\.initial))
            let message = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Object)
            let payload = try XCTUnwrap(message["createSurface"] as? Object)
            let nodes = try XCTUnwrap(payload["components"] as? [Object])
            for node in nodes where node["@catalogId"] as? String == catalog {
                seen.insert(try XCTUnwrap(node["component"] as? String))
            }
        }
        XCTAssertEqual(seen, Set(available.keys))
    }
    #endif

    func testVisibleExampleIsAComposedSurfaceWithNoAutomaticTimerOrHiddenValuesInDraft() throws {
        let example = A2UIVisualExamples.focus
        XCTAssertTrue(A2UIVisualExamples.prompt.hasSuffix("\n" + example))
        var form = try A2UIForm(surface(example))
        let plan = try field("plan", form)
        let duration = try field("clock", form)
        let image = try XCTUnwrap(form.surface.cover)
        XCTAssertEqual(image.child, "dial")
        XCTAssertEqual(image.layers.count, 11)
        XCTAssertTrue(form.hasVisibleRing(for: duration.id))
        XCTAssertTrue(plan.chips)
        XCTAssertTrue(form.clocks.isEmpty)
        XCTAssertEqual(form.countdown("clock")?.reading(at: start).time, "25:00")
        guard case .conditional(let branch) = form.surface.nodes["options"],
              case .presets(let shortcuts) = form.surface.nodes["quick"] else { return XCTFail() }
        XCTAssertEqual(form.activeChild(branch), "hint")
        form.set(.choices(["b"]), for: plan)
        XCTAssertEqual(form.activeChild(branch), "quick")
        XCTAssertEqual(shortcuts.target, "clock")
        XCTAssertEqual(shortcuts.values, [15, 25])
        form.set(.number(15), for: duration)
        form.toggleClock("clock", at: start)
        let later = start.advanced(by: .milliseconds(2_400))
        let text = try XCTUnwrap(form.summary(asJSON: false, at: later))
        XCTAssertTrue(text.contains("14:58"))
        let json = try XCTUnwrap(form.summary(asJSON: true, at: later))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Object])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?["value"] as? [String], plan.visibleLabels(.choices(["b"])))
        XCTAssertTrue((rows.last?["value"] as? String)?.contains("14:58") == true)
        for forbidden in [catalog, "hint", "/minutes", "@path", "quick", "#23534A"] {
            XCTAssertFalse(json.contains(forbidden))
        }
    }

    func testCountdownUsesAbsoluteDeadlineAndDoesNotRoundAwayPartialSecondsWhenPaused() throws {
        var clock = A2UICountdown(seconds: 3)
        XCTAssertNil(clock.nextChange(after: start))
        clock.toggle(at: start)
        let pause = start.advanced(by: .milliseconds(990))
        XCTAssertEqual(clock.nextChange(after: pause), start.advanced(by: .seconds(1)))
        XCTAssertEqual(clock.nextChange(after: pause, phaseOnly: true), start.advanced(by: .seconds(3)))
        clock.toggle(at: pause)
        let resume = start.advanced(by: .seconds(40))
        XCTAssertEqual(clock.reading(at: resume).phase, .paused)
        XCTAssertNil(clock.nextChange(after: resume))
        clock.toggle(at: resume)
        XCTAssertEqual(clock.nextChange(after: resume), resume.advanced(by: .milliseconds(10)))
        XCTAssertEqual(clock.reading(at: resume.advanced(by: .milliseconds(9))).remaining, 3)
        XCTAssertEqual(clock.reading(at: resume.advanced(by: .milliseconds(10))).remaining, 2)
        let end = resume.advanced(by: .milliseconds(2_010))
        XCTAssertEqual(clock.reading(at: end).phase, .finished)
        XCTAssertEqual(clock.reading(at: end).fraction, 0)
        XCTAssertNil(clock.nextChange(after: end))
        XCTAssertEqual(clock.reading(at: end.advanced(by: .seconds(300))).time, "00:00")
        XCTAssertEqual(A2UICountdown(seconds: 86_400).reading(at: start).time, "24:00:00")
    }

    func testFinishedClockIgnoresLatePauseAndCanRestartResetOrChangeDuration() throws {
        var form = try A2UIForm(surface(A2UIVisualExamples.focus))
        let timer = try field("clock", form)
        form.toggleClock("clock", at: start)
        let end = start.advanced(by: .seconds(1_500))
        form.toggleClock("clock", expecting: .running, at: end)
        XCTAssertEqual(form.countdown("clock")?.reading(at: end).phase, .finished)
        form.toggleClock("clock", expecting: .finished, at: end)
        XCTAssertEqual(form.countdown("clock")?.reading(at: end).phase, .running)
        form.toggleClock("clock", at: end.advanced(by: .seconds(31)))
        form.set(.number(25), for: timer)
        XCTAssertEqual(form.countdown("clock")?.reading(at: end).time, "24:29")
        form.set(.number(15), for: timer)
        XCTAssertEqual(form.countdown("clock")?.reading(at: end).phase, .ready)
        form.toggleClock("clock", at: end)
        form.resetClock("clock")
        XCTAssertTrue(form.clocks.isEmpty)
        XCTAssertEqual(form.countdown("clock")?.reading(at: end).time, "15:00")
    }

    func testRefreshAndComparisonKeepIndependentClockStatesAndFlagDurationChanges() throws {
        var current = try A2UIForm(surface(A2UIVisualExamples.focus))
        current.toggleClock("clock", at: start)
        let frozen = current.comparisonSnapshot(at: start.advanced(by: .seconds(3)))
        let later = start.advanced(by: .seconds(10))
        XCTAssertEqual(frozen.countdown("clock")?.reading(at: later).time, "24:57")
        XCTAssertEqual(frozen.countdown("clock")?.reading(at: later).phase, .running)
        let refreshed = try A2UIForm(updated(25), restoring: current)
        XCTAssertEqual(refreshed.countdown("clock")?.reading(at: later).time, "24:50")
        XCTAssertTrue(refreshed.canQuote)
        var revised = try A2UIForm(updated(20), restoring: refreshed)
        XCTAssertEqual(revised.conflicts["clock"]?.canKeep, true)
        XCTAssertFalse(revised.canQuote)
        let timer = try field("clock", revised)
        revised.set(revised.value(for: timer), for: timer)
        XCTAssertTrue(revised.canQuote)
        XCTAssertEqual(revised.countdown("clock")?.reading(at: later).time, "24:50")
        revised.set(timer.initial, for: timer)
        XCTAssertEqual(revised.countdown("clock")?.reading(at: later).time, "20:00")
        let seconds = try surface(edited("clock") { $0["unit"] = "seconds" })
        let changed = A2UIForm(seconds, restoring: current)
        XCTAssertEqual(changed.conflicts["clock"]?.canKeep, false)
        XCTAssertTrue(changed.clocks.isEmpty)
        let deleted = #"{"version":"1.0","deleteSurface":{"surfaceId":"focus"}}"#
        let again = try surface([A2UIVisualExamples.focus, deleted, A2UIVisualExamples.focus].joined(separator: "\n"))
        XCTAssertTrue(A2UIForm(again, restoring: current).clocks.isEmpty)
    }

    func testSameRingCanDisplayNormalizedSliderProgressAndLiteralValues() throws {
        var form = try A2UIForm(surface(A2UIVisualExamples.progress))
        guard case .ring(let ring) = form.surface.nodes["indicator"] else { return XCTFail() }
        let checks = try field("checks", form)
        XCTAssertEqual(form.fraction(for: ring), 0.7)
        form.set(.number(10), for: checks)
        XCTAssertEqual(form.fraction(for: ring), 0.25)
        XCTAssertNil(form.countdown("checks"))
        let literal = try edited("indicator", in: A2UIVisualExamples.progress) {
            $0["source"] = nil
            $0["value"] = 0.875
        }
        let manual = try A2UIForm(surface(literal))
        guard case .ring(let fixed) = manual.surface.nodes["indicator"] else { return XCTFail() }
        XCTAssertEqual(manual.fraction(for: fixed), 0.875)
        XCTAssertFalse(manual.hasVisibleRing(for: "checks"))
    }

    func testMalformedOrUndeclaredVisualsAndIncompatibleBindingsAreRejected() throws {
        let cases: [(String, String, Any?)] = [
            ("dial", "@catalogId", nil), ("clock", "@catalogId", A2UIDocument.catalog),
            ("plan", "@catalogId", catalog), ("sky", "@catalogId", "urn:other"),
            ("dial", "source", "missing"), ("dial", "source", "plan"), ("dial", "value", 0.4),
            ("dial", "tint", "green"), ("sky", "aspect", true), ("sky", "aspect", 4),
            ("sky", "child", "root"), ("options", "equals", "unknown"), ("options", "source", "clock"),
            ("options", "otherwise", "quick"), ("plan", "variant", "multipleSelection"),
            ("quick", "target", "plan"), ("quick", "values", [15, 15]), ("quick", "values", [10.5, 15]),
            ("clock", "value", 1_441), ("clock", "value", false), ("clock", "value", 2.5),
            ("clock", "unit", "hours"), ("clock", "value", ["@path": "/unknown"]),
            ("clock", "autostart", true), ("sky", "onTap", "open"), ("options", "child", "options")
        ]
        for (id, key, replacement) in cases {
            let input = try edited(id) { $0[key] = replacement }
            XCTAssertThrowsError(try surface(input), "\(id).\(key)")
        }
        for value in [0, 1_441] { XCTAssertThrowsError(try updated(value)) }
        let invalid = try edited("clock") { $0["action"] = ["event": "notify"] }
        let patch = #"{"version":"1.0","updateComponents":{"surfaceId":"focus","components":[{"id":"clock","component":"Countdown","@catalogId":"urn:mimi:visuals:1","label":"Time","unit":"minutes","value":15}]}}"#
        XCTAssertThrowsError(try surface(invalid + "\n" + patch))
    }

    func testConditionalBranchesCannotHideEditableFieldsOrSuppressTheOnlyTimeReadout() throws {
        let reduced = try edited("root") { $0["children"] = ["sky", "plan", "options"] }
        let hidden = try edited("options", in: reduced) { $0["otherwise"] = "clock" }
        let nested = try edited("clock", in: hidden) {
            $0 = ["id": "clock", "component": "Column", "children": ["hint", "time"]]
        }
        let add = #"{"version":"1.0","updateComponents":{"surfaceId":"focus","components":[{"id":"time","component":"Countdown","@catalogId":"urn:mimi:visuals:1","label":"Time","unit":"minutes","value":15}]}}"#
        XCTAssertThrowsError(try surface(nested + "\n" + add)) {
            XCTAssertEqual($0 as? A2UIDocument.Failure, .unsupported)
        }
        let noRing = try edited("sky") { $0["child"] = nil }
        let condition = try edited("quick", in: noRing) {
            $0 = ["id": "quick", "component": "Column", "children": ["dial"]]
        }
        var form = try A2UIForm(surface(condition))
        XCTAssertFalse(form.hasVisibleRing(for: "clock"))
        let plan = try field("plan", form)
        form.set(.choices(["b"]), for: plan)
        XCTAssertTrue(form.hasVisibleRing(for: "clock"))
    }

    @MainActor
    func testChoicesWrapIntoBalancedRowsButOrdinaryRowsKeepReadingOrder() {
        let options = A2UIColumns(minimum: 68, spacing: 8, wraps: true)
        XCTAssertEqual(options.columnCount(width: 328, count: 4), 4)
        XCTAssertEqual(options.columnCount(width: 290, count: 4), 2)
        XCTAssertEqual(options.columnCount(width: 143, count: 4), 1)
        XCTAssertEqual(A2UIColumns(minimum: 120).columnCount(width: 328, count: 4), 1)
    }

    func testDrawingArraysEnforceGeometryAndWorkLimits() throws {
        let point = ["circle": [40, 20, 2], "fill": "#123456"] as Object
        let polygon = ["polygon": Array(repeating: 20, count: 128), "fill": "#123456"] as Object
        let invalid: [[Object]] = [
            [["polygon": [1, 2, 3, 4], "fill": "#123456"]],
            [["circle": [0, 10, 0], "fill": "#123456"]],
            [["curve": [10, 30, 20, 40, 30, 50, 70, 80], "stroke": "#abcdef", "width": 3]],
            [["curve": [10, 30, 20, 40, 30, 1001], "stroke": "#abcdef", "width": 3]],
            [["polygon": Array(repeating: 20, count: 130), "fill": "#123456"]],
            Array(repeating: point, count: 33), Array(repeating: polygon, count: 9)
        ]
        for layers in invalid {
            let document = try edited("sky") { $0["layers"] = layers }
            XCTAssertThrowsError(try surface(document))
        }
        let atLimit = try edited("sky") { $0["layers"] = Array(repeating: polygon, count: 8) }
        XCTAssertNotNil(try surface(atLimit).cover)
    }

    func testPresetsOptionalLabelAndHeadingTitleDecodeTogether() throws {
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(A2UIVisualExamples.focus.utf8)) as? Object)
        var create = try XCTUnwrap(doc["createSurface"] as? Object)
        var components = try XCTUnwrap(create["components"] as? [Object])
        if let rootIndex = components.firstIndex(where: { $0["id"] as? String == "root" }),
           var children = components[rootIndex]["children"] as? [String] {
            children.insert("title", at: 0)
            components[rootIndex]["children"] = children
        }
        components.append(["id": "title", "component": "Text", "text": "山间专注站", "variant": "h2"])
        if let quickIndex = components.firstIndex(where: { $0["id"] as? String == "quick" }) {
            components[quickIndex]["label"] = ["@path": "/presetLabel"]
        }
        create["components"] = components
        var model = (create["dataModel"] as? Object) ?? [:]
        model["presetLabel"] = "快捷时长"
        create["dataModel"] = model
        doc["createSurface"] = create

        let encoded = try String(decoding: JSONSerialization.data(withJSONObject: doc), as: UTF8.self)
        let decoded = try surface(encoded)
        XCTAssertEqual(decoded.nodes["title"], A2UISurface.Node.text("山间专注站", style: .h2))
        guard case .presets(let presets) = decoded.nodes["quick"] else {
            return XCTFail("expected presets node")
        }
        XCTAssertEqual(presets.label, "快捷时长")
    }

    @MainActor
    func testVersionComparisonIncludesStandaloneRingsAndInlineIllustrations() throws {
        func standaloneRing(_ value: Double) -> String {
            ##"{"version":"1.0","createSurface":{"surfaceId":"progress","catalogId":"\##(A2UIDocument.catalog)","components":[{"id":"root","component":"ProgressRing","@catalogId":"\##(catalog)","label":"进度","value":\##(value),"tint":"#2D6A4F"}],"dataModel":{}}}"##
        }
        let before = A2UIForm(try surface(standaloneRing(0.25)))
        let after = A2UIForm(try surface(standaloneRing(0.75)))
        XCTAssertEqual(ConversationVersionComparison.snapshotNodeIDs(in: before), ["root"])
        XCTAssertEqual(ConversationVersionComparison.snapshotNodeIDs(in: after), ["root"])

        let columnWithRing = ##"{"version":"1.0","createSurface":{"surfaceId":"progress","catalogId":"\##(A2UIDocument.catalog)","components":[{"id":"root","component":"Column","children":["title","ring"]},{"id":"title","component":"Text","text":"构建进度"},{"id":"ring","component":"ProgressRing","@catalogId":"\##(catalog)","label":"进度","value":0.75,"tint":"#2D6A4F"}],"dataModel":{}}}"##
        XCTAssertEqual(ConversationVersionComparison.snapshotNodeIDs(in: A2UIForm(try surface(columnWithRing))), ["title", "ring"])

        let focusForm = A2UIForm(try surface(A2UIVisualExamples.focus))
        let focusIDs = ConversationVersionComparison.snapshotNodeIDs(in: focusForm)
        XCTAssertEqual(focusIDs.first, "sky")
        XCTAssertEqual(focusIDs.filter { $0 == "sky" }.count, 1)
    }

    func testVisualComponentsAcceptKebabCaseIDsAcrossReferences() throws {
        let doc = ##"{"version":"1.0","createSurface":{"surfaceId":"progress-ring","catalogId":"\##(A2UIDocument.catalog)","components":[{"component":"Column","id":"root","children":["title","progress","progress-control","progress-presets"]},{"component":"Text","id":"title","text":"进度"},{"@catalogId":"\##(catalog)","component":"ProgressRing","id":"progress","label":"进度","source":"progress-control"},{"component":"Slider","id":"progress-control","label":"进度（%）","min":0,"max":100,"steps":100,"value":25},{"@catalogId":"\##(catalog)","component":"Presets","id":"progress-presets","label":"快捷进度（%）","target":"progress-control","values":[25,50,75,100]}],"dataModel":{}}}"##
        let decoded = try surface(doc)
        let form = A2UIForm(decoded)
        guard case .ring(let ring) = decoded.nodes["progress"] else { return XCTFail("missing ring") }
        XCTAssertEqual(form.fraction(for: ring), 0.25)
        guard case .presets(let presets) = decoded.nodes["progress-presets"] else { return XCTFail("missing presets") }
        XCTAssertEqual(presets.target, "progress-control")
        XCTAssertEqual(presets.label, "快捷进度（%）")
    }

    func testProgressRingReadsSingleSelectPercentageAndDecimalChoicePickers() throws {
        let percentDoc = ##"{"version":"1.0","createSurface":{"surfaceId":"ring-buttons","catalogId":"\##(A2UIDocument.catalog)","components":[{"id":"root","component":"Column","children":["ring","stage"]},{"id":"ring","component":"ProgressRing","@catalogId":"\##(catalog)","label":"进度","source":"stage","tint":"#23534A"},{"id":"stage","component":"ChoicePicker","label":"进度档位","displayStyle":"chips","options":[{"label":"25%","value":"25%"},{"label":"50%","value":"50%"},{"label":"75%","value":"75%"},{"label":"100%","value":"100%"}],"value":["25%"]}],"dataModel":{}}}"##
        var form = try A2UIForm(surface(percentDoc))
        guard case .ring(let ring) = form.surface.nodes["ring"] else { return XCTFail("missing ring") }
        let stage = try field("stage", form)
        XCTAssertEqual(form.fraction(for: ring), 0.25)
        form.choose(.init(value: "75%", label: "75%"), for: stage)
        XCTAssertEqual(form.fraction(for: ring), 0.75)
        form.choose(.init(value: "100%", label: "100%"), for: stage)
        XCTAssertEqual(form.fraction(for: ring), 1.0)
        XCTAssertEqual(form.summary(asJSON: false), "进度档位 · 100%")

        let decimalDoc = ##"{"version":"1.0","createSurface":{"surfaceId":"ring-decimals","catalogId":"\##(A2UIDocument.catalog)","components":[{"id":"root","component":"Column","children":["ring","level"]},{"id":"ring","component":"ProgressRing","@catalogId":"\##(catalog)","label":"进度","source":"level"},{"id":"level","component":"ChoicePicker","label":"比例","displayStyle":"chips","options":[{"label":"开始","value":"0"},{"label":"八分之一","value":"12.5%"},{"label":"四分之一","value":"0.25"},{"label":"完成","value":"1"}],"value":[]}],"dataModel":{}}}"##
        var decimalForm = try A2UIForm(surface(decimalDoc))
        guard case .ring(let decimalRing) = decimalForm.surface.nodes["ring"] else { return XCTFail("missing ring") }
        let level = try field("level", decimalForm)
        XCTAssertEqual(decimalForm.fraction(for: decimalRing), 0)
        decimalForm.choose(.init(value: "12.5%", label: "八分之一"), for: level)
        XCTAssertEqual(try XCTUnwrap(decimalForm.fraction(for: decimalRing)), 0.125, accuracy: 1e-9)
        decimalForm.choose(.init(value: "0.25", label: "四分之一"), for: level)
        XCTAssertEqual(decimalForm.fraction(for: decimalRing), 0.25)
        decimalForm.choose(.init(value: "1", label: "完成"), for: level)
        XCTAssertEqual(decimalForm.fraction(for: decimalRing), 1.0)
    }

    func testProgressRingTracksMultipleSelectionChecklistRatio() throws {
        let checklistDoc = ##"{"version":"1.0","createSurface":{"surfaceId":"checklist-ring","catalogId":"\##(A2UIDocument.catalog)","components":[{"id":"root","component":"Column","children":["ring","tasks"]},{"id":"ring","component":"ProgressRing","@catalogId":"\##(catalog)","label":"完成度","source":"tasks","tint":"#385BBA"},{"id":"tasks","component":"ChoicePicker","label":"发布检查","variant":"multipleSelection","options":[{"label":"单测通过","value":"unit"},{"label":"真机安装","value":"device"},{"label":"视觉核对","value":"visual"},{"label":"推送分支","value":"push"}],"value":[]}],"dataModel":{}}}"##
        var form = try A2UIForm(surface(checklistDoc))
        guard case .ring(let ring) = form.surface.nodes["ring"] else { return XCTFail("missing ring") }
        let tasks = try field("tasks", form)
        XCTAssertEqual(form.fraction(for: ring), 0)
        form.choose(.init(value: "unit", label: "单测通过"), for: tasks)
        XCTAssertEqual(form.fraction(for: ring), 0.25)
        form.choose(.init(value: "device", label: "真机安装"), for: tasks)
        XCTAssertEqual(form.fraction(for: ring), 0.5)
        form.choose(.init(value: "visual", label: "视觉核对"), for: tasks)
        XCTAssertEqual(form.fraction(for: ring), 0.75)
        form.choose(.init(value: "push", label: "推送分支"), for: tasks)
        XCTAssertEqual(form.fraction(for: ring), 1.0)
        form.choose(.init(value: "device", label: "真机安装"), for: tasks)
        XCTAssertEqual(form.fraction(for: ring), 0.75)

        let thirdsDoc = ##"{"version":"1.0","createSurface":{"surfaceId":"thirds","catalogId":"\##(A2UIDocument.catalog)","components":[{"id":"root","component":"Column","children":["ring","steps"]},{"id":"ring","component":"ProgressRing","@catalogId":"\##(catalog)","label":"步骤","source":"steps"},{"id":"steps","component":"ChoicePicker","label":"检查项","variant":"multipleSelection","options":[{"label":"构建","value":"build"},{"label":"测试","value":"test"},{"label":"安装","value":"install"}],"value":["build"]}],"dataModel":{}}}"##
        let thirds = try A2UIForm(surface(thirdsDoc))
        guard case .ring(let thirdRing) = thirds.surface.nodes["ring"] else { return XCTFail("missing ring") }
        XCTAssertEqual(try XCTUnwrap(thirds.fraction(for: thirdRing)), 1.0 / 3.0, accuracy: 1e-9)
    }

    func testProgressRingRejectsInvalidOrAmbiguousSingleSelectChoiceValues() {
        let invalidValues = [
            "25", "101%", "1.01", "-0.25", "-10%", "+0.5", "1e-1",
            "25%%", ".5", "5.", " 25%", "nan", "inf", "done", "%"
        ]
        for bad in invalidValues {
            let doc = ##"{"version":"1.0","createSurface":{"surfaceId":"bad-ring","catalogId":"\##(A2UIDocument.catalog)","components":[{"id":"root","component":"Column","children":["ring","stage"]},{"id":"ring","component":"ProgressRing","@catalogId":"\##(catalog)","label":"进度","source":"stage"},{"id":"stage","component":"ChoicePicker","label":"进度档位","displayStyle":"chips","options":[{"label":"25%","value":"25%"},{"label":"异常项","value":"\##(bad)"}],"value":["25%"]}],"dataModel":{}}}"##
            XCTAssertThrowsError(try surface(doc), "Expected malformed for option value \(bad)") { error in
                XCTAssertEqual(error as? A2UIDocument.Failure, .malformed, "Unexpected error for \(bad)")
            }
        }
    }
}
