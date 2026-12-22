import XCTest
@testable import MimiRemote

final class A2UIDocumentTests: XCTestCase {
    private let path = "/project/focus.a2ui.jsonl"
    private let end = #"{"version":"1.0","deleteSurface":{"surfaceId":"focus"}}"#

    private func message(_ components: String, data: String = "{}") -> String {
        #"{"version":"1.0","createSurface":{"surfaceId":"focus","catalogId":"\#(A2UIDocument.catalog)","components":[\#(components)],"dataModel":\#(data)}}"#
    }

    private func slider(_ value: String = "25", steps: String = "11", max: Int = 60) -> String {
        #"{"component":"Slider","id":"root","label":"Minutes","min":5,"max":\#(max),"value":\#(value),"steps":\#(steps)}"#
    }

    private func surface(_ source: String) throws -> A2UISurface {
        try XCTUnwrap(A2UIDocument.decode(Data(source.utf8)))
    }

    private func invalid(_ source: String, _ failure: A2UIDocument.Failure? = nil, line: UInt = #line) {
        XCTAssertThrowsError(try A2UIDocument.decode(Data(source.utf8)), line: line) { error in
            if let failure { XCTAssertEqual(error as? A2UIDocument.Failure, failure, line: line) }
        }
    }

    func testOnlyExplicitProjectLinksInMarkdownBecomeControls() throws {
        func plan(_ text: String) -> HTMLArtifactPresentation {
            HTMLArtifactPresentation(blocks: MarkdownParser.shared.parse(text).blocks,
                                     references: ConversationFileReferenceDetector.references(in: text),
                                     workspace: "/project", acceptsEmbeds: false)
        }
        let link = "[Choose](./focus.a2ui.jsonl)"
        let parsed = plan("One\n\n\(link)\n\nNext\n\n- [Other](other.A2UI.JSONL)\n- \(link)")
        XCTAssertEqual(parsed.insertions[2], [.controls(.init(path: path, name: "focus.a2ui.jsonl"))])
        XCTAssertEqual(parsed.insertions[4]?.count, 1)
        XCTAssertEqual(parsed.paths, [path, "/project/other.A2UI.JSONL"])
        let inline = String(UnicodeScalar(96))
        for text in [path, "~~~json\n\(link)\n~~~", "\(inline)\(link)\(inline)", "> \(link)", "!\(link)",
                     "![preview \(link) and [page](page.html)](/project/pic.png)",
                     "[External](https://example.invalid/options.a2ui.jsonl)", A2UIPrompt.example] {
            XCTAssertTrue(plan(text).insertions.isEmpty)
        }
    }

    func testRejectsAmbiguousDestinationsAndOtherWorkspaces() {
        let file = "focus.a2ui.jsonl"
        for source in [file, "./" + file, path, "file://" + path] {
            XCTAssertEqual(A2UIDocument.reference(source, workspace: "/project/")?.path, path)
        }
        for prefix in ["../", "x/%2E%2E/", "file:", "file://remote/", "//server/", "~/", "https://host/",
                       "/project-old/", "/another/", "x%5c", "/project/%00", "/project/%0a", "/project/%e2%80%ae"] {
            XCTAssertNil(A2UIDocument.reference(prefix + file, workspace: "/project"), "Prefix \(prefix)")
        }
        for source in [file + "?x", file + "#part", file + "/.", file + ".zip", ".a2ui.jsonl"] {
            XCTAssertNil(A2UIDocument.reference(source, workspace: "/project"))
        }
        XCTAssertNil(A2UIDocument.reference(path, workspace: nil))
        XCTAssertNil(A2UIDocument.reference(file, workspace: "C:/project"))
    }

    func testAutomaticHTMLPrefersAnExplicitEmbeddingOverProjectLinksAndIgnoresBarePaths() {
        func automatic(_ text: String) -> HTMLArtifact? {
            HTMLArtifactPresentation(blocks: MarkdownParser.shared.parse(text).blocks,
                                     references: ConversationFileReferenceDetector.references(in: text),
                                     workspace: "/project").preferredHTML
        }
        let link = "[Timer](./timer.html)"
        let embed = #"<agent-embed src="file:///project/clock.html"></agent-embed>"#
        XCTAssertEqual(automatic(link + "\n\n[Second](./other.html)")?.name, "timer.html")
        XCTAssertEqual(automatic("/project/timer.html\n\n" + link)?.name, "timer.html")
        XCTAssertEqual(automatic(link + "\n\n" + embed)?.name, "clock.html")
        let block = String(repeating: "a", count: 32)
        let tag = "<mimi-visualization id=\"\(block)\"></mimi-visualization>"
        let mixed = MarkdownParser.shared.parse(tag + "\n\n" + link).blocks
        let item = HTMLArtifact.Item(turnID: "turn", itemID: "item")
        let available = HTMLArtifactPresentation(blocks: mixed, references: [], codexItem: item, workspace: "/project")
        XCTAssertEqual(available.preferredHTML?.isVisualization, true)
        let disabled = HTMLArtifactPresentation(blocks: mixed, references: [], codexItem: item,
                                                workspace: "/project", allowsVisualization: false)
        XCTAssertEqual(disabled.preferredHTML?.name, "timer.html")
        XCTAssertEqual(disabled.insertions, available.insertions)
        for text in ["/project/timer.html", "> \(link)", "~~~\n\(link)\n~~~", "!\(link)",
                     "[Other](/project-other/index.html)", "[Remote](https://example.invalid/index.html)",
                     #"<agent-embed src="file:///outside/clock.html"></agent-embed>"#] {
            XCTAssertNil(automatic(text))
        }
    }

    func testVisibleShortcutEmitsACompleteAndUsableExample() throws {
        let example = A2UIPrompt.example
        XCTAssertTrue(A2UIPrompt.text.contains("](./options.a2ui.jsonl)"))
        XCTAssertTrue(A2UIPrompt.text.hasSuffix(example))
        let built = try surface(example)
        XCTAssertEqual(built.fields.map(\.id), ["plan", "duration"])
        XCTAssertEqual(built.nodes["root"], .column(["plan", "duration"]))
        XCTAssertEqual(built.version.count, 64)
        guard case .slider(let scale) = built.fields[1].kind else { return XCTFail() }
        XCTAssertEqual(scale.step, 5)
        XCTAssertEqual(scale.snapped(14.2), 15)
        XCTAssertEqual(scale.snapped(-1), 5)
        XCTAssertEqual(scale.snapped(500), 60)
    }

    func testOrderedReplayUsesFinalBindingsAndDropsUnreferencedData() throws {
        let create = message("""
        {"component":"Column","id":"root","children":["row","split","range"]},
        {"component":"Row","id":"row","children":["left","right"]},
        {"component":"Text","id":"left","text":{"@path":"/info/note"}},
        {"component":"Text","id":"right","text":"Old"},
        {"component":"Divider","id":"split"},
        \(slider(#"{"@path":"/minutes"}"#).replacingOccurrences(of: "root", with: "range"))
        """.replacingOccurrences(of: "\n", with: ""), data: #"{"info":{"note":"A"},"other":"invisible"}"#)
        let updated = create + "\r\n" + """
        {"version":"1.0","updateDataModel":{"surfaceId":"focus","path":"/minutes","value":15}}
        {"version":"1.0","updateDataModel":{"surfaceId":"focus","path":"/info/note","value":"Better"}}
        {"version":"1.0","updateComponents":{"surfaceId":"focus","components":[{"id":"right","component":"Text","text":"B","variant":"caption"}]}}
        """
        let resolved = try surface(updated)
        XCTAssertEqual(resolved.nodes["left"], .text("Better", style: .body))
        XCTAssertEqual(resolved.nodes["right"], .text("B", style: .caption))
        XCTAssertEqual(resolved.nodes["split"], .divider)
        XCTAssertEqual(resolved.fields.first?.initial, .number(15))
        let form = A2UIForm(resolved)
        XCTAssertEqual(form.summary(asJSON: false), "Minutes · 15")
        XCTAssertEqual(form.summary(asJSON: true), #"[{"label":"Minutes","value":15}]"#)
        invalid(updated + "\n" + #"{"version":"1.0","updateDataModel":{"surfaceId":"focus","path":"/minutes","value":null}}"#)
        invalid(updated + "\n" + "{")
    }

    func testDeleteAndRecreateDoesNotReuseEditsOrOrphanUpdates() throws {
        let original = message(slider())
        let deleted = original + "\n" + end
        XCTAssertNil(try A2UIDocument.decode(Data(deleted.utf8)))
        invalid(end)
        invalid(deleted + "\n" + end)
        invalid(original + "\n" + original)
        invalid(original + "\n" + end.replacingOccurrences(of: "focus", with: "another"))
        invalid(deleted + "\n" + #"{"version":"1.0","updateDataModel":{"surfaceId":"focus","value":{}}}"#)
        var first = A2UIForm(try surface(original))
        first.set(.number(15), for: first.surface.fields[0])
        let next = A2UIForm(try surface(deleted + "\n" + original), restoring: first)
        XCTAssertEqual(next.surface.generation, 2)
        XCTAssertTrue(next.edits.isEmpty)
        XCTAssertEqual(next.summary(asJSON: false), "Minutes · 25")
    }

    func testRejectsActionsNetworkCatalogsUnsupportedBindingsAndUnexpectedKeys() {
        let valid = message(slider())
        invalid(valid.replacingOccurrences(of: A2UIDocument.catalog, with: "https://example.invalid"), .unsupported)
        invalid(valid.replacingOccurrences(of: "1.0", with: "0.9"))
        for type in ["Button", "Image", "WebView", "Function", "Approval", "TextField"] {
            invalid(valid.replacingOccurrences(of: "Slider", with: type), .unsupported)
        }
        invalid(valid.replacingOccurrences(of: #""label""#, with: #""action":{},"label""#), .unsupported)
        invalid(valid.replacingOccurrences(of: #""catalogId""#, with: #""sendDataModel":true,"catalogId""#), .unsupported)
        invalid(message(slider(#"{"@path":"/missing"}"#)))
        invalid(message(slider(#"{"@path":"/../minutes"}"#)))
        invalid(message(slider(#"{"@function":"execute"}"#)), .unsupported)
        invalid(message(slider(#"{"@path":"/key","extra":1}"#)), .unsupported)
        invalid(valid + "\n" + #"{"version":"1.0","callRendererFunction":{"surfaceId":"focus"}}"#, .unsupported)
        invalid(valid.replacingOccurrences(of: "Minutes", with: "Line\\nbreak"))
        invalid(valid.replacingOccurrences(of: "Minutes", with: "Minutes\u{202e}"))
    }

    func testBoundedGraphRejectsInvalidTopologyAndOversizedInput() {
        invalid("")
        invalid(" \n\t")
        invalid(String(repeating: " ", count: A2UIDocument.byteLimit + 1), .limit)
        invalid(String(repeating: " ", count: A2UIDocument.messageLimit + 1), .limit)
        invalid(Array(repeating: message(slider()) + "\n" + end, count: 17).joined(separator: "\n"), .limit)
        invalid(message(#"{"id":"root","component":"Column","children":["absent"]}"#))
        invalid(message(#"{"id":"root","component":"Row","children":["root"]}"#))
        let leaf = #"{"id":"leaf","component":"Text","text":"ok"}"#
        invalid(message(slider() + "," + leaf))
        invalid(message(slider() + "," + slider()))
        invalid(message(#"{"id":"root","component":"Column","children":["leaf","leaf"]},"# + leaf))
        let nodes = (0..<8).map { i in
            let id = i == 0 ? "root" : "item\(i)"
            return #"{"id":"\#(id)","component":"Column","children":["item\#(i + 1)"]}"#
        }
        invalid(message((nodes + [leaf.replacingOccurrences(of: "leaf", with: "item8")]).joined(separator: ",")), .limit)
        invalid(message(Array(repeating: slider(), count: 65).joined(separator: ",")), .limit)
        let ids = (1...13).map { "slider\($0)" }
        let fields = ids.map { slider().replacingOccurrences(of: "root", with: $0).replacingOccurrences(of: "Minutes", with: $0) }
        let names = ids.map { "\"\($0)\"" }.joined(separator: ",")
        invalid(message(#"{"id":"root","component":"Column","children":[\#(names)]},"# + fields.joined(separator: ",")), .limit)
    }

    func testChecksNumberTypeRangeAndDivisionCountIncludingContinuousSliders() throws {
        for value in ["true", "false", "null", #""25""#, "24.5", "4", "65", "1e900"] {
            invalid(message(slider(value)))
        }
        for steps in ["false", "3.5", "0", "-1", "1001"] { invalid(message(slider(steps: steps))) }
        invalid(message(slider(max: 5)))
        let free = message(slider("12.75").replacingOccurrences(of: #","steps":11"#, with: ""))
        let field = try XCTUnwrap(surface(free).fields.first)
        guard case .slider(let scale) = field.kind else { return XCTFail() }
        XCTAssertNil(scale.step)
        XCTAssertTrue(scale.accepts(12.345))
        XCTAssertFalse(scale.accepts(.infinity))
    }

    func testPickerSendsOnlyDisplayLabelsInDisplayOrder() throws {
        let control = #"{"id":"root","component":"ChoicePicker","label":"Style","variant":"multipleSelection","value":[],"options":[{"label":"Red","value":"privateA"},{"label":"Blue","value":"privateB"}]}"#
        var form = A2UIForm(try surface(message(control)))
        let field = form.surface.fields[0]
        guard case .picker(let options, _) = field.kind else { return XCTFail() }
        XCTAssertNil(form.summary(asJSON: true))
        form.choose(options[1], for: field)
        form.choose(options[0], for: field)
        XCTAssertEqual(form.summary(asJSON: true), #"[{"label":"Style","value":["Red","Blue"]}]"#)
        form.choose(options[0], for: field)
        XCTAssertEqual(form.summary(asJSON: false), "Style · Blue")
        form.set(.choices(["privateB","privateB"]), for: field)
        XCTAssertEqual(form.summary(asJSON: false), "Style · Blue")
        invalid(message(control.replacingOccurrences(of: "Red", with: "Blue")))
        invalid(message(control.replacingOccurrences(of: "privateA", with: "privateB")))
        invalid(message(control.replacingOccurrences(of: "[]", with: #"["absent"]"#)))
        let renamed = try surface(message(control.replacingOccurrences(of: "Blue", with: "Other")))
        let conflict = A2UIForm(renamed, restoring: form)
        XCTAssertEqual(conflict.conflicts[field.id]?.canKeep, false)
        XCTAssertFalse(conflict.canQuote)
    }

    func testReloadRetainsEditsAndRequiresConflictResolution() throws {
        var form = A2UIForm(try surface(message(slider())))
        form.set(.number(15), for: form.surface.fields[0])
        let same = A2UIForm(try surface(message(slider(), data: #"{"unrelated":1}"#)), restoring: form)
        XCTAssertEqual(same.summary(asJSON: false), "Minutes · 15")
        let new = try surface(message(slider("35")))
        var pending = A2UIForm(new, restoring: same)
        XCTAssertEqual(pending.conflicts["root"]?.canKeep, true)
        XCTAssertNil(pending.summary(asJSON: true))
        XCTAssertFalse(A2UIForm(new, restoring: pending).canQuote)
        pending.set(.number(15), for: new.fields[0])
        XCTAssertTrue(pending.canQuote)
        XCTAssertEqual(pending.summary(asJSON: false), "Minutes · 15")
        let changed = try surface(message(slider("25", steps: "2", max: 45)))
        var invalidated = A2UIForm(changed, restoring: pending)
        XCTAssertEqual(invalidated.conflicts["root"]?.canKeep, false)
        XCTAssertNil(invalidated.summary(asJSON: false))
        invalidated.set(.number(25), for: changed.fields[0])
        XCTAssertEqual(invalidated.summary(asJSON: false), "Minutes · 25")
    }

    func testDecimalSliderReloadWithMatchingValueDoesNotRaiseConflict() throws {
        func decimalSlider(_ value: String) -> String {
            #"{"component":"Slider","id":"root","label":"Opacity","min":0,"max":1,"value":\#(value),"steps":10}"#
        }
        let firstSurface = try surface(message(decimalSlider("0.1")))
        let firstField = firstSurface.fields[0]
        guard case .slider(let scale) = firstField.kind else { return XCTFail() }
        let snapped = scale.snapped(0.3)
        XCTAssertEqual(snapped, 0.3)

        var form = A2UIForm(firstSurface)
        form.set(.number(snapped), for: firstField)
        XCTAssertEqual(form.summary(asJSON: false), "Opacity · 0.3")

        // Agent adopts 0.3; even if an edit held IEEE-754 drift (3 * 0.1), reload must not conflict.
        let updatedSurface = try surface(message(decimalSlider("0.3")))
        let reloaded = A2UIForm(updatedSurface, restoring: form)
        XCTAssertTrue(reloaded.conflicts.isEmpty)
        XCTAssertTrue(reloaded.edits.isEmpty)
        XCTAssertTrue(reloaded.canQuote)

        var drifted = A2UIForm(firstSurface)
        drifted.set(.number(3 * 0.1), for: firstField)
        let driftedReload = A2UIForm(updatedSurface, restoring: drifted)
        XCTAssertTrue(driftedReload.conflicts.isEmpty)
        XCTAssertTrue(driftedReload.edits.isEmpty)
        XCTAssertTrue(driftedReload.canQuote)
    }

    func testTextHeadingVariantsDecodeAndRejectUnknownVariants() throws {
        let components = [
            #"{"id":"root","component":"Column","children":["t1","t2","t3","t4","t5","tb","tc"]}"#,
            #"{"id":"t1","component":"Text","text":"Title","variant":"h1"}"#,
            #"{"id":"t2","component":"Text","text":"Section","variant":"h2"}"#,
            #"{"id":"t3","component":"Text","text":"Sub","variant":"h3"}"#,
            #"{"id":"t4","component":"Text","text":"Minor","variant":"h4"}"#,
            #"{"id":"t5","component":"Text","text":"Label","variant":"h5"}"#,
            #"{"id":"tb","component":"Text","text":"Body"}"#,
            #"{"id":"tc","component":"Text","text":"Note","variant":"caption"}"#
        ].joined(separator: ",")
        let decoded = try surface(message(components))
        XCTAssertEqual(decoded.nodes["t1"], .text("Title", style: .h1))
        XCTAssertEqual(decoded.nodes["t2"], .text("Section", style: .h2))
        XCTAssertEqual(decoded.nodes["t3"], .text("Sub", style: .h3))
        XCTAssertEqual(decoded.nodes["t4"], .text("Minor", style: .h4))
        XCTAssertEqual(decoded.nodes["t5"], .text("Label", style: .h5))
        XCTAssertEqual(decoded.nodes["tb"], .text("Body", style: .body))
        XCTAssertEqual(decoded.nodes["tc"], .text("Note", style: .caption))
        invalid(message(#"{"id":"root","component":"Text","text":"Bad","variant":"markdown"}"#), .unsupported)
    }

    func testKebabCaseComponentIDsAreAcceptedWhileLeadingHyphenIsRejected() throws {
        let components = [
            #"{"id":"root","component":"Column","children":["intro-text","focus-minutes"]}"#,
            #"{"id":"intro-text","component":"Text","text":"Ready","variant":"caption"}"#,
            #"{"id":"focus-minutes","component":"Slider","label":"Minutes","min":5,"max":60,"steps":11,"value":25}"#
        ].joined(separator: ",")
        let decoded = try surface(message(components))
        XCTAssertEqual(decoded.nodes["intro-text"], .text("Ready", style: .caption))
        XCTAssertEqual(decoded.fields.map(\.id), ["focus-minutes"])
        invalid(message(#"{"id":"root","component":"Column","children":["-bad"]},{"id":"-bad","component":"Text","text":"No"}"#))
    }
}
