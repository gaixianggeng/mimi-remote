import Combine
import XCTest
import UIKit
import WebKit
@testable import MimiRemote

@MainActor
final class HTMLArtifactTests: XCTestCase {
    private let item = HTMLArtifact.Item(turnID: "turn", itemID: "fixture-answer")!
    private let block = DebugHTMLHistoryTransport.blockID

    func testIndependentEmbedsStayBetweenTheirOwnParagraphsEvenForTheSameFile() {
        let embed = #"<agent-embed src="file:///tmp/timer.html"></agent-embed>"#
        let text = ["First", embed, "Next", embed, "Last"].joined(separator: "\n\n")
        let plan = presentation(text)
        XCTAssertEqual(plan.blocks.map(\.visibleCopyText), ["First", "Next", "Last"])
        XCTAssertEqual(plan.paths, ["/tmp/timer.html"])
        XCTAssertEqual(plan.insertions.keys.sorted(), [1, 2])
        XCTAssertEqual(plan.insertions[1], plan.insertions[2])
        XCTAssertTrue(presentation(text, acceptsEmbeds: false).insertions.isEmpty)
    }

    func testLocalLinksAndPlainPathsOfferPreviewWithoutTreatingWebURLsAsFiles() {
        let plan = presentation("""
        The [timer](./demo/timer%20one.html) is ready.

        - [Save](file:///project/index.HTML)
        - [Online](https://example.invalid/index.html)

        Result: /project/other.html
        """)
        XCTAssertEqual(plan.paths, ["/project/demo/timer one.html", "/project/index.HTML", "/project/other.html"])
        XCTAssertEqual(plan.insertions.keys.sorted(), [1, 2, 3])
        XCTAssertTrue(plan.insertions.values.joined().allSatisfy {
            if case .file(_, embedded: false) = $0 { return true }
            return false
        })
        for source in ["../out.html", "%2E%2E/out.html", "https://example.invalid/a.html",
                       "file://server/a.html", "file:demo.html", "./a.html?x", "//server/a.html", "a.txt"] {
            XCTAssertNil(HTMLArtifactPresentation.localHTML(source, workspace: "/project"))
        }
        XCTAssertNil(HTMLArtifactPresentation.localHTML("relative.html", workspace: nil))
    }

    func testExamplesAndUntrustedMarkupNeverOfferInteractiveBehavior() {
        let tag = "<mimi-visualization id=\"\(block)\"></mimi-visualization>"
        for text in ["~~~html\n\(tag)\n~~~", "«\(tag)»", "> \(tag)", "    \(tag)",
                     "«/project/other.md»", "`/project/other.html`", "~~~\n/tmp/page.html\n~~~",
                     "> [Example](./timer.html)", "![alt](/tmp/page.html)", "[/tmp/page.html](https://example.invalid)",
                     "![preview [page](page.html)](/project/pic.png)",
                     "<div>\n\(tag)\n</div>", "<agent-embed src=\"https://example.invalid/remote.html\"></agent-embed>"] {
            XCTAssertTrue(presentation(text).insertions.isEmpty, "Unexpected interactive example")
        }
        let blocks = MarkdownParser.shared.parse(tag).blocks
        XCTAssertTrue(HTMLArtifactPresentation(blocks: blocks, references: []).insertions.isEmpty)
        let text = "before\n\n\(tag)\n\nafter"
        let plan = presentation(text)
        XCTAssertEqual(plan.insertions[1], [.visualization(item, blockID: block)])
        XCTAssertEqual(plan.blocks.map(\.visibleCopyText), ["before", "after"])
    }

    func testMissingItemAndOverflowRenderOnlyReadablePlaceholders() {
        let tag = "<mimi-visualization id=\"\(block)\"></mimi-visualization>"
        let text = "Before\n\n\(tag)\nAfter\n\n~~~html\n\(tag)\n~~~"
        let visible = ConversationMarkdownPresentation.displayContent(from: text)
        XCTAssertEqual(visible, "Before\n\n\(L10n.text("ui.html_codex_title"))\nAfter\n\n~~~html\n\(tag)\n~~~")
        XCTAssertEqual(ConversationMarkdownPresentation.displayContent(from: text, preservingVisualizations: true), text)
        let fallback = HTMLArtifactPresentation(blocks: MarkdownParser.shared.parse(visible).blocks, references: [])
        XCTAssertTrue(fallback.insertions.isEmpty)
        XCTAssertTrue(fallback.blocks.last?.visibleCopyText.contains(tag) == true)
        let many = presentation(Array(repeating: tag, count: 13).joined(separator: "\n\n"))
        XCTAssertEqual(many.insertions.values.joined().count, 12)
        XCTAssertEqual(many.blocks.map(\.visibleCopyText), [L10n.text("ui.html_codex_title")])
    }

    func testDisplayAndCopyRedactPrivateDirectivesButKeepCode() {
        let raw = "\u{e200}visualize\u{e202}{\"path\":\"/home/fixture/timer.html\"}\u{e201}"
        for line in [raw, String(raw.dropLast(3)), "\u{e200}visu"] {
            XCTAssertEqual(ConversationMarkdownPresentation.displayContent(from: "one\n\(line)\ntwo"), "one\n[HTML]\ntwo")
        }
        let code = "~~~text\n\(raw)\n~~~"
        XCTAssertEqual(ConversationMarkdownPresentation.displayContent(from: code), code)
        XCTAssertEqual(ConversationMarkdownPresentation.displayContent(from: "See \(raw) and \(raw) below"),
                       "See [HTML] and [HTML] below")
        let copy = ConversationMessage(role: .assistant, content: """
        <agent-embed src="file:///tmp/timer.html"></agent-embed>

        <mimi-visualization id="\(block)"></mimi-visualization>

        ~~~html
        <agent-embed src="file:///tmp/literal.html"></agent-embed>
        ~~~
        """, sendStatus: .confirmed).visibleCopyText
        XCTAssertTrue(copy.contains("timer.html") && copy.contains("/tmp/literal.html"))
        XCTAssertFalse(copy.contains(block) || copy.contains("/tmp/timer.html"))
    }

    func testAgyIncludesItsKnownStylesRuntimeInTheApplicationBundle() throws {
        let script = try XCTUnwrap(AgyTailwindRuntime.script)
        XCTAssertFalse(script.isEmpty)
    }

    func testUnsupportedDependenciesAndOversizeDocumentsFailBeforeExecution() throws {
        let artifact = HTMLArtifact.visualization(item, blockID: block)
        for source in ["<script src='app.js'></script>", "<img src='cover.png'>", "<link rel='stylesheet' href='a.css'>",
                       "<script type='module'>import {plot} from 'https://example.invalid/module'</script>",
                       "<script type='module'>import * as Plot from 'plot'</script>",
                       "<style>.cover { background: url( './picture.jpg' ) }</style>",
                       "<viz-calendar></viz-calendar>", "<dash-card></dash-card>",
                       "<script>const page={addSelect(){}}; page.addSelect(); import('https://example.invalid/module.js')</script>"] {
            let page = try AgyHTMLPreviewSource(data: Data(source.utf8))
            XCTAssertThrowsError(try page.requireSupportedDependencies(artifact: artifact))
        }
        let custom = try AgyHTMLPreviewSource(data: Data("""
        <script>
          const page = {addSelect() { return this }, addToggle() { return this }};
          page.addSelect().addToggle();
        </script>
        """.utf8))
        XCTAssertNoThrow(try custom.requireSupportedDependencies(artifact: artifact))
        let agy = HTMLArtifact.file(.init(path: "/tmp/timer.html", name: "timer.html"), embedded: true)
        let known = try AgyHTMLPreviewSource(data: Data("<script src='\(AgyHTMLPreviewSource.scriptURL)'></script>".utf8))
        XCTAssertThrowsError(try known.requireSupportedDependencies(artifact: artifact))
        XCTAssertNoThrow(try known.requireSupportedDependencies(artifact: agy))
        let offline = String(decoding: known.document(themeCSS: "", includeTailwind: false), as: UTF8.self)
        XCTAssertFalse(offline.contains("tailwind.js"))
        XCTAssertFalse(known.isFullPage)
        let complete = try AgyHTMLPreviewSource(data: Data("<!DOCTYPE html><body>Page</body>".utf8))
        XCTAssertTrue(complete.isFullPage)
        let inline = try AgyHTMLPreviewSource(data: Data("""
        <style>.image{background:url('data:image/png;base64,AA==')}</style>
        <img src="data:image/png;base64,AA==">
        <svg><path fill="url(#gradient)"></path></svg>
        """.utf8))
        XCTAssertNoThrow(try inline.requireSupportedDependencies(artifact: artifact))
        let sample = try AgyHTMLPreviewSource(data: Data(DebugHTMLPreviewSample.timer.utf8))
        XCTAssertNoThrow(try sample.requireSupportedDependencies(artifact: artifact))
        XCTAssertThrowsError(try HTMLPreviewDocument(bytes: Data()))
        XCTAssertThrowsError(try HTMLPreviewDocument(bytes: Data(repeating: 65, count: HTMLPreviewDocument.maximumSize + 1)))
        let partial = FileReadResponse(path: "/tmp/file.html", name: "file.html", contentType: "text/html", size: 2,
                                       contentBase64: Data([1]).base64EncodedString())
        XCTAssertThrowsError(try HTMLPreviewDocument(file: partial))
    }

    func testDependencyChecksRespectMarkupScriptAndStyleBoundaries() throws {
        let artifact = HTMLArtifact.visualization(item, blockID: block)
        let demo = """
        <p>📄 import "x", export { y } from "page", url(photo), .addToggle()</p>
        <!-- <iframe></iframe> <script src="\(AgyHTMLPreviewSource.scriptURL)"></script> -->
        <textarea><img src="relative.png"></textarea>
        <img alt="show src='sample' >" src="data:image/png;base64,AA==">
        <style>/* url(placeholder.png) */.label::after {content: "url(text)"} .icon {fill:url(#svg)}</style>
        <script type="module">
          // import "no.js"
          /* export {item} from "module" */
          const caption = 'import "literal"';
          const dataUrl = "data:image/png;base64,AA==";
          const markup = `<img src="${dataUrl}">`;
        </script>
        <script type="application/json">{"sample":"demo.addSelect()"}</script>
        <script>
          const local = {addSelect() { return "select" }, addToggle() { return "toggle" }};
          window.localResult = local.addSelect() + local.addToggle();
        </script>
        """
        let page = try AgyHTMLPreviewSource(data: Data(demo.utf8))
        XCTAssertNoThrow(try page.requireSupportedDependencies(artifact: artifact))
        XCTAssertFalse(page.usesTailwind)
        XCTAssertTrue(String(decoding: page.document(themeCSS: ""), as: UTF8.self).contains(demo))
        for failure in [#"<img alt=">" src="a.png">"#, "<iframe></iframe>", "<style>@import 'a.css';</style>",
                        "<div style=\"background: url('local.jpg')\"></div>", "<script>import('lib')</script>",
                        "<script type=module>export { line } from 'utils'</script>",
                        "<script type=module>import 'library'</script>",
                        "<script type=module>const local={addToggle(){return this}};local.addToggle();export {local} from 'library'</script>"] {
            let source = try AgyHTMLPreviewSource(data: Data((demo + failure).utf8))
            XCTAssertThrowsError(try source.requireSupportedDependencies(artifact: artifact), failure)
        }
        let duplicate = try AgyHTMLPreviewSource(data: Data("""
        <script src="\(AgyHTMLPreviewSource.scriptURL)" src="\(AgyHTMLPreviewSource.scriptURL)"></script>
        """.utf8))
        XCTAssertFalse(String(decoding: duplicate.document(themeCSS: "", includeTailwind: false),
                              as: UTF8.self).contains("<script"))
    }

    func testCodexColorPickerAndSliderUpdateAndRestoreThePage() async throws {
        let html = """
        <body><button onclick="this.textContent='B'">A</button><script>
          const design = {gap:18, accent:'#83bfff'};
          const tweak = new Tweak({container:document.body, onChange:()=>{
            document.body.style.setProperty('--accent', design.accent);
            document.body.style.gap = design.gap + 'px';
          }});
          tweak.addSlider(design, 'gap', {min:12, max:26, unit:'px'});
          tweak.addColorPicker(design, 'accent', {label:'Accent', reference:'--accent'});
          tweak.addColorPicker({text:'var(--text)'}, 'text').addColorPicker({ink:'#A3b'}, 'ink');
        </script></body>
        """
        let view = try await loadPreview(html)
        let session = HTMLWebSession()
        session.webView = view
        await session.update()
        XCTAssertEqual(session.metadata?.controls.map(\.label), ["gap", "Accent", "ink"])
        XCTAssertEqual(session.metadata?.controls.map(\.value), [18, 0x83BFFF, 0xAA33BB])
        await session.update("slider", index: 0, value: 21)
        await session.update("color", index: 1, value: 0x0357A9)
        await session.update("color", index: 1, value: 0x1000000)
        await session.update("save")
        let previous = HTMLLastView(version: "one", title: nil, thumbnail: nil,
                                    widgetState: try XCTUnwrap(session.metadata?.state), scene: nil)
        let restored = try await loadPreview(html, previous: previous)
        for page in [view, restored] {
            let result = try await page.evaluateJavaScript("""
            const button = document.querySelector('button'); button.click();
            [button.textContent, document.body.style.gap, document.body.style.getPropertyValue('--accent')]
            """)
            XCTAssertEqual(result as? [String], ["B", "21px", "#0357a9"])
        }
    }

    func testCodexPageWithCompletePictureKeepsVerifiedControlsAndNotesLimitedTweakTools() async throws {
        let html = """
        <!doctype html><html><head><title>Modes</title></head><body>
          <div class="viz-carousel">
            <section data-variant="A"><svg width="24" height="24"><circle cx="12" cy="12" r="10"/></svg><span id="value">A</span></section>
            <section data-variant="B"><span>B</span></section>
          </div>
          <script>
            const design = {size: 18, accent: '#336699'};
            function draw() {
              document.getElementById('value').textContent = design.size + ' ' + design.accent;
              document.body.style.fontSize = design.size + 'px';
              document.body.style.setProperty('--accent', design.accent);
            }
            const tweak = new Tweak({container: document.body, onChange: draw});
            tweak.addSlider(design, 'size', {min: 12, max: 24, step: 1, label: 'Size'});
            tweak.addColorPicker(design, 'accent', {label: 'Accent'});
          </script>
          <script>
            if (globalThis.Tweak) {
              const optional = new Tweak({container: document.body, onChange: draw});
              optional.addSelect(design, 'size', {label: 'Choice'})
                .addDropdown(design, 'accent', {label: 'Dropdown'})
                .addToggle(design, 'size', {label: 'Toggle'});
            }
            draw();
            document.getElementById('value').textContent += ' ready';
          </script>
        </body></html>
        """
        let view = try await loadPreview(html)
        let player = makePlayer()
        player.session.webView = view
        let session = player.session
        await session.update()
        XCTAssertTrue(session.ready)
        XCTAssertNil(session.failure)
        XCTAssertEqual(session.metadata?.limited, true)
        XCTAssertEqual(session.metadata?.controls.map(\.label), ["Size", "Accent"])
        XCTAssertEqual(session.metadata?.controls.map(\.value), [18, 0x336699])
        XCTAssertEqual(session.metadata?.variants, ["A", "B"])
        XCTAssertEqual(player.notice, L10n.text("ui.html_adjust_unavailable"))
        let initial = try await view.evaluateJavaScript("document.getElementById('value').textContent") as? String
        XCTAssertEqual(initial, "18 #336699 ready")

        await session.update("slider", index: 0, value: 21)
        await session.update("color", index: 1, value: 0x0357A9)
        await session.update("scene", index: 1)
        XCTAssertEqual(session.metadata?.controls.map(\.value), [21, 0x0357A9])
        XCTAssertEqual(session.metadata?.scene, 1)
        XCTAssertEqual(session.metadata?.sceneLabel, "B")
        XCTAssertEqual(player.notice, L10n.text("ui.html_adjust_unavailable"))
        let adjusted = try await view.evaluateJavaScript(
            "[document.body.style.fontSize, document.body.style.getPropertyValue('--accent')]"
        ) as? [String]
        XCTAssertEqual(adjusted, ["21px", "#0357a9"])

        await session.update("save")
        let saved = try XCTUnwrap(session.metadata?.state)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let values = try XCTUnwrap(object["values"] as? [NSNumber]).map { $0.intValue }
        XCTAssertEqual(values, [21, 0x0357A9])
        let previous = HTMLLastView(version: "v1", title: nil, thumbnail: nil, widgetState: saved, scene: 1)
        let restoredView = try await loadPreview(html, previous: previous)
        let restored = HTMLWebSession()
        restored.webView = restoredView
        await restored.update()
        XCTAssertTrue(restored.ready)
        XCTAssertEqual(restored.metadata?.limited, true)
        XCTAssertEqual(restored.metadata?.scene, 1)
        XCTAssertEqual(restored.metadata?.sceneLabel, "B")
        XCTAssertEqual(restored.metadata?.controls.map(\.label), ["Size", "Accent"])
        XCTAssertEqual(restored.metadata?.controls.map(\.value), [21, 0x0357A9])
    }

    func testPageOwnedTweakMethodNamesRunWithoutLimitingOrNotice() async throws {
        let html = """
        <body><span id="result">pending</span><span id="host">pending</span><script>
          const custom = {
            value: 'A',
            addSelect() { this.value += '-select'; return this; },
            addDropdown() { this.value += '-dropdown'; return this; },
            addToggle() { this.value += '-toggle'; return this; }
          };
          custom.addSelect().addDropdown().addToggle();
          document.getElementById('result').textContent = custom.value;
          const t = new Tweak({container: document.body});
          document.getElementById('host').textContent = typeof t.addDropdown;
        </script></body>
        """
        let view = try await loadPreview(html)
        let player = makePlayer()
        player.session.webView = view
        let session = player.session
        await session.update()
        XCTAssertTrue(session.ready)
        XCTAssertNil(session.failure)
        XCTAssertEqual(session.metadata?.limited, false)
        XCTAssertNil(player.notice)
        let result = try await view.evaluateJavaScript("document.getElementById('result').textContent") as? String
        XCTAssertEqual(result, "A-select-dropdown-toggle")
        let host = try await view.evaluateJavaScript("document.getElementById('host').textContent") as? String
        XCTAssertEqual(host, "function")
    }

    func testOrdinaryProjectPageHasNoHostAPIAndKeepsOwnMethods() async throws {
        let html = """
        <body><span id="result">pending</span><script>
          const own = {addSelect() { return 'select'; }, addToggle() { return 'toggle'; }};
          document.getElementById('result').textContent =
            [typeof window.openai, typeof window.Tweak, own.addSelect(), own.addToggle()].join(':');
        </script></body>
        """
        let view = try await loadPreview(html, visualization: false)
        let session = HTMLWebSession()
        session.webView = view
        await session.update()
        XCTAssertTrue(session.ready)
        XCTAssertNil(session.failure)
        XCTAssertEqual(session.metadata?.limited, false)
        let result = try await view.evaluateJavaScript("document.getElementById('result').textContent") as? String
        XCTAssertEqual(result, "undefined:undefined:select:toggle")
    }

    func testBlankPageThatOnlyRequestsUnsupportedTweakControlsStillFails() async throws {
        let view = try await loadPreview("""
        <body>
          <button hidden>Hidden button</button>
          <input type="hidden" value="fixture">
          <canvas style="display: none" width="24" height="24"></canvas>
          <script>
            new Tweak({container: document.body, onChange: () => {}})
              .addSelect({}, 'choice', {label: 'Choice'})
              .addDropdown({}, 'theme', {label: 'Theme'})
              .addToggle({}, 'enabled', {label: 'Enabled'});
          </script>
        </body>
        """)
        let session = HTMLWebSession()
        session.webView = view
        await session.update()
        XCTAssertEqual(session.failure, .rendering)
        XCTAssertFalse(session.ready)
        XCTAssertNil(session.metadata)
    }

    func testHiddenElementsDoNotCountAsVisibleContentForFailedStartup() async throws {
        let hiddenView = try await loadPreview("""
        <body>
          <button hidden>Hidden button</button>
          <button style="display: none">Also hidden</button>
          <input type="hidden" value="fixture">
          <svg hidden width="24" height="24"><circle cx="12" cy="12" r="10"></circle></svg>
          <svg width="0" height="0"></svg>
          <canvas style="display: none" width="24" height="24"></canvas>
          <script>throw new Error('failed setup')</script>
        </body>
        """)
        let hiddenSession = HTMLWebSession()
        hiddenSession.webView = hiddenView
        await hiddenSession.update()
        XCTAssertEqual(hiddenSession.failure, .rendering)
        XCTAssertFalse(hiddenSession.ready)

        for visible in [
            "<body><svg width=\"24\" height=\"24\"><circle cx=\"12\" cy=\"12\" r=\"10\"></circle></svg><script>throw new Error('failed setup')</script></body>",
            "<body><canvas width=\"24\" height=\"24\"></canvas><script>throw new Error('failed setup')</script></body>"
        ] {
            let view = try await loadPreview(visible)
            let session = HTMLWebSession()
            session.webView = view
            await session.update()
            XCTAssertTrue(session.ready, visible)
            XCTAssertNil(session.failure, visible)
            XCTAssertEqual(session.metadata?.limited, false, visible)
        }
    }

    func testFullPageCarouselAndCaptureSurviveRuntimeErrors() async throws {
        let previous = HTMLLastView(version: "one", title: nil, thumbnail: nil, widgetState: nil, scene: 1)
        XCTAssertTrue(previous.canRestore)
        let view = try await loadPreview("""
        <!doctype html><html><head><title>Two scenes</title>
        <style>[data-variant] { display: grid; }</style></head>
        <body><div class="viz-carousel">
          <article data-variant="A">First</article>
          <article data-variant="B"><button id="choice" aria-pressed="true">Second</button></article>
        </div><script>
          window.options = {size: 2};
          new Tweak().addSlider(options, 'size', {min: 1, max: 3});
          document.getElementById("choice").onclick = () => {
            Promise.reject(new Error("nonfatal"));
            throw new Error("button failed");
          };
        </script></body></html>
        """, previous: previous)
        let session = HTMLWebSession()
        session.webView = view
        await session.update()
        XCTAssertTrue(session.ready)
        XCTAssertEqual(session.metadata?.scene, 1)
        let display = "Array.from(document.querySelectorAll('[data-variant]'), el => getComputedStyle(el).display)"
        let initial = try await view.evaluateJavaScript(display)
        XCTAssertEqual(initial as? [String], ["none", "grid"])
        _ = try await view.evaluateJavaScript("document.getElementById('choice').click()")
        await session.update("scene", index: 0)
        let after = try await view.evaluateJavaScript(display)
        XCTAssertEqual(after as? [String], ["grid", "none"])
        await session.update("slider", index: 0, value: 3)
        await session.update("capture")
        XCTAssertTrue(session.ready)
        XCTAssertEqual(session.metadata?.sceneLabel, "A")
        XCTAssertEqual(session.metadata?.controls.first?.value, 3)
        let image = try await session.snapshot()
        XCTAssertGreaterThan(image.size.width, 0)
        await session.update("save")
        XCTAssertNotNil(session.metadata?.state)
        _ = try await view.evaluateJavaScript("window.options.size = NaN")
        await session.update("capture")
        XCTAssertTrue(session.ready)
        XCTAssertTrue(session.metadata?.controls.isEmpty == true)
        XCTAssertNil(session.metadata?.selections)
        await session.update("save")
        XCTAssertNil(session.metadata?.state)
        XCTAssertNil(session.failure)
    }

    func testBlankPageWithStartupFailureIsStillRejected() async throws {
        let view = try await loadPreview("<body><script>throw new Error('failed setup')</script></body>")
        let session = HTMLWebSession()
        session.webView = view
        await session.update()
        XCTAssertEqual(session.failure, .rendering)
        XCTAssertFalse(session.ready)
        XCTAssertFalse(session.retriedStartup)
    }

    func testStartupProcessLossAllowsOneReplacementAndIgnoresOldCallbacks() async throws {
        let session = HTMLWebSession()
        let first = makeWebView()
        session.webView = first
        session.contentProcessTerminated(in: first)
        XCTAssertTrue(session.retriedStartup)
        XCTAssertNil(session.failure)
        XCTAssertNil(session.webView)

        let replacement = try await loadPreview("<title>Recovered</title><button>Ready</button>")
        session.webView = replacement
        session.navigationFailed(in: first, error: URLError(.cannotLoadFromNetwork))
        session.contentProcessTerminated(in: first)
        XCTAssertTrue(session.webView === replacement)
        await session.update()
        XCTAssertTrue(session.ready)
        XCTAssertEqual(session.metadata?.title, "Recovered")
    }

    func testStartupDoesNotLoopOrRetryUnrelatedNavigationErrors() {
        let session = HTMLWebSession()
        let view = makeWebView()
        session.webView = view
        session.navigationFailed(in: view, error: URLError(.cancelled))
        XCTAssertFalse(session.retriedStartup)
        XCTAssertNil(session.failure)
        let terminated = NSError(domain: WKErrorDomain, code: WKError.Code.webContentProcessTerminated.rawValue)
        session.navigationFailed(in: view, error: terminated)
        XCTAssertTrue(session.retriedStartup)
        XCTAssertNil(session.failure)
        let replacement = makeWebView()
        session.webView = replacement
        session.contentProcessTerminated(in: replacement)
        XCTAssertEqual(session.failure, .rendering)
        XCTAssertFalse(session.ready)

        let rejected = HTMLWebSession()
        rejected.webView = view
        rejected.navigationFailed(in: view, error: URLError(.unsupportedURL))
        XCTAssertEqual(rejected.failure, .rendering)
        XCTAssertFalse(rejected.retriedStartup)
    }

    func testProcessLossOncePreviewIsReadyRequiresManualRetry() async throws {
        let view = try await loadPreview("<button>Ready</button>")
        let session = HTMLWebSession()
        session.webView = view
        await session.update()
        XCTAssertTrue(session.ready)
        session.contentProcessTerminated(in: view)
        XCTAssertFalse(session.retriedStartup)
        XCTAssertFalse(session.ready)
        XCTAssertEqual(session.failure, .rendering)
    }

    func testInlineHeightFitsTheChatWithoutLosingTheDocumentMeasurement() {
        let session = HTMLWebSession()
        session.measureInlineContent(2_500)
        let tall = session.fittedHeight(in: 680, context: 96)
        XCTAssertGreaterThan(tall, 516)
        XCTAssertGreaterThan(session.fittedHeight(in: 680, context: 52), tall)
        XCTAssertLessThan(session.fittedHeight(in: 680, context: 200), tall)
        XCTAssertLessThanOrEqual(session.fittedHeight(in: 285, context: 96), 285 - 88)
        XCTAssertEqual(session.fittedHeight(in: 680, context: 96), tall)
        session.measureInlineContent(99.8)
        XCTAssertEqual(session.fittedHeight(in: 680, context: 96), 100)
        session.measureInlineContent(.infinity)
        XCTAssertEqual(session.fittedHeight(in: 680, context: 96), 100)
    }

    func testInlineSizeReaderIsIsolatedAndStopsAfterDetachingThePage() async throws {
        let view = try await loadPreview("<style>body { margin: 0; height: 112px }</style><button>Ready</button>")
        let session = HTMLWebSession()
        session.webView = view
        await session.update()
        XCTAssertTrue(session.ready)
        let stopped = expectation(description: "Pending resize read released")
        let reader = Task { @MainActor in
            await session.followInlineSize()
            stopped.fulfill()
        }
        defer { reader.cancel() }
        func observing() async throws -> Bool {
            let result = try await view.callAsyncJavaScript(
                "return !!window.__mimiSize", arguments: [:], in: nil, contentWorld: .defaultClient
            )
            return result as? Bool == true
        }
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            if try await observing() { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let started = try await observing()
        XCTAssertTrue(started)
        XCTAssertEqual(session.inlineHeight, 112, accuracy: 1)
        let exposed = try await view.evaluateJavaScript("!!window.__mimiSize") as? Bool
        XCTAssertEqual(exposed, false)
        session.webView = nil
        reader.cancel()
        await fulfillment(of: [stopped], timeout: 4)
        let stillReading = try await observing()
        XCTAssertFalse(stillReading)
    }

    private func makePlayer() -> HTMLPreviewPlayer {
        let key = HTMLPreviewKey(messageID: "message", artifact: .visualization(item, blockID: block), ordinal: 0)
        return HTMLPreviewPlayer(request: HTMLPreviewRequest(key: key, scope: makeStore().htmlPreviewScope), automatic: false)
    }

    private func makeWebView(previous: HTMLLastView? = nil, visualization: Bool = true) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(
            HTMLPreviewBridge.script(restoring: previous, visualization: visualization)
        )
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 480), configuration: configuration)
    }

    private func loadPreview(_ html: String, previous: HTMLLastView? = nil, visualization: Bool = true) async throws -> WKWebView {
        let view = makeWebView(previous: previous, visualization: visualization)
        let source = try AgyHTMLPreviewSource(data: Data(html.utf8))
        let artifact: HTMLArtifact = visualization ? .visualization(item, blockID: block)
            : .file(.init(path: "/tmp/page.html", name: "page.html"), embedded: true)
        try source.requireSupportedDependencies(artifact: artifact)
        let observer = PreviewLoadObserver()
        view.navigationDelegate = observer
        defer { view.navigationDelegate = nil }
        view.loadHTMLString(String(decoding: source.document(themeCSS: ""), as: UTF8.self), baseURL: nil)
        // 加载失败时不能继续在空页面上验证控件，否则会把一次导航失败报成一串状态回归。
        let result = await XCTWaiter.fulfillment(of: [observer.finished], timeout: 12)
        guard result == .completed else {
            view.stopLoading()
            throw URLError(.timedOut)
        }
        if let error = observer.error { throw error }
        return view
    }

    func testMetadataBoundsAndPrivateStateStayOutOfDraft() throws {
        let slider: [String: Any] = ["min": 1, "max": 5, "step": 1, "unit": "px"]
        let control: [String: Any] = ["id": 0, "kind": ["slider": slider], "value": 2, "label": "Height"]
        func color(_ value: Double) -> [String: Any] {
            ["id": 1, "kind": ["color": [String: Any]()], "value": value, "label": "Accent"]
        }
        func metadata(_ changes: [String: Any] = [:]) throws -> HTMLPreviewMetadata {
            var json: [String: Any] = ["title": "Timer", "scene": 0, "variants": ["Mode B"], "problem": false,
                                       "limited": false,
                                       "controls": [control, color(0x0357A9)], "saved": #"{"private":"private fixture"}"#]
            json.merge(changes, uniquingKeysWith: { _, new in new })
            return try HTMLPreviewMetadata.decode(String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        }
        for invalid in [-1.0, 0.5, 16_777_216] {
            XCTAssertThrowsError(try metadata(["controls": [color(invalid)]]))
        }
        XCTAssertThrowsError(try metadata(["controls": [control, control]]))
        XCTAssertThrowsError(try metadata(["problem": true]))
        XCTAssertThrowsError(try metadata(["limited": "yes"]))
        XCTAssertFalse(try metadata().limited)
        XCTAssertTrue(try metadata(["limited": true]).limited)
        XCTAssertThrowsError(try metadata(["scene": 2]))
        XCTAssertThrowsError(try metadata(["variants": Array(repeating: "test", count: 13)]))
        XCTAssertNil(try metadata(["saved": String(repeating: "x", count: 16_385)]).state)
        XCTAssertThrowsError(try metadata(["selections": Array(repeating: "label", count: 5)]))
        XCTAssertThrowsError(try metadata(["selections": [String(repeating: "a", count: 41)]]))
        let info = try metadata(["selections": ["15 分钟", "15 分钟", "/hidden/test.html"]])
        XCTAssertNotNil(info.state)
        let summary = HTMLFeedback(selection: makeStore().currentSelectionLease(), destination: .draft(images: true),
                                   name: "Timer", metadata: info, image: UIImage(), annotate: false).summary
        XCTAssertTrue(summary.contains("Mode B") && summary.contains("Height 2px"))
        XCTAssertTrue(summary.contains("Accent #0357A9"))
        XCTAssertEqual(summary.components(separatedBy: "15 分钟").count, 2)
        XCTAssertFalse(summary.contains("private fixture") || summary.contains("/hidden"))
    }

    func testCacheRespectsPresentationLifetimeAndScope() throws {
        let store = makeStore()
        store.appStore.replaceCapabilityNegotiation(
            .init(wasNegotiated: true, declared: ["interactive_artifact_v1"], statuses: []),
            preserving: store.appStore.activeHostState
        )
        let cache = ConversationHTMLPreviews()
        let lease = store.htmlPreviewScope
        let key = HTMLPreviewKey(messageID: "message", artifact: .visualization(item, blockID: block), ordinal: 0)
        cache.open(key, in: lease)
        let request = try XCTUnwrap(cache.presented)
        cache.save(HTMLLastView(version: "version", title: nil, thumbnail: nil, widgetState: nil, scene: 0), for: request)
        cache.presented = nil
        XCTAssertNotNil(cache.lastView(key, in: lease))
        store.selectedSessionID = "other"
        XCTAssertNil(cache.lastView(key, in: store.htmlPreviewScope))
        cache.reset()
        cache.save(HTMLLastView(version: "late", title: nil, thumbnail: nil, widgetState: nil, scene: 0), for: request)
        XCTAssertNil(cache.lastView(key, in: lease))
    }

    func testPreviewRequiresTheSameProviderConnectionAndNegotiatedAccess() throws {
        let store = makeStore()
        let key = HTMLPreviewKey(messageID: "message", artifact: .visualization(item, blockID: block), ordinal: 0)
        let previews = ConversationHTMLPreviews()
        previews.open(key, in: store.htmlPreviewScope)
        XCTAssertNil(previews.presented)
        store.appStore.replaceCapabilityNegotiation(
            .init(wasNegotiated: true, declared: ["interactive_artifact_v1"], statuses: []),
            preserving: store.appStore.activeHostState
        )
        previews.open(key, in: store.htmlPreviewScope)
        let request = try XCTUnwrap(previews.presented)
        XCTAssertTrue(store.canDisplayHTML(request))
        store.webSocketConnectionGeneration += 1
        XCTAssertFalse(store.canDisplayHTML(request))
        previews.reset()
        previews.open(key, in: store.htmlPreviewScope)
        let current = try XCTUnwrap(previews.presented)
        XCTAssertTrue(store.canDisplayHTML(current))
        store.appStore.replaceCapabilityNegotiation(.notNegotiated, preserving: store.appStore.activeHostState)
        XCTAssertFalse(store.canDisplayHTML(current))
        let agy = try XCTUnwrap(presentation(#"<agent-embed src="file:///tmp/timer.html"></agent-embed>"#).insertions[0]?.first)
        XCTAssertFalse(store.htmlPreviewScope.permits(agy))
        XCTAssertTrue(makeStore(runtime: "agy").htmlPreviewScope.permits(agy))
        XCTAssertFalse(makeStore(runtime: "claude").htmlPreviewScope.permits(agy))
    }

    func testQuoteAppendsLatestVisibleDraftAndOneImageExactlyOnceForAllProviders() throws {
        for runtime in ["claude", "agy", "codex"] {
            let store = makeStore(runtime: runtime)
            let scope = ComposerDraftScopeKey.session("thread")
            store.appendComposerDraftText("older", to: scope)
            let selection = store.currentSelectionLease()
            let destination = try XCTUnwrap(store.quoteDestination(for: selection))
            XCTAssertTrue(destination.acceptsImage)
            let quote = ConversationQuote(selection: selection)
            var updates = 0
            let observe = store.composerDraftAppends.sink { update in
                XCTAssertNotNil(update.committedQuote)
                updates += 1
            }
            let live = store.composerQuotePreflights.sink { request in
                request.snapshot = ComposerDraftSnapshot(text: "newer", attachments: [.image(url: "old", detail: .auto)],
                                                         voiceDraftNeedsReview: true)
            }
            try quote.append(to: store, destination: destination, text: "one", image: attachment)
            try quote.append(to: store, destination: destination, text: "two", image: attachment)
            let draft = store.composerDraft(for: scope)
            XCTAssertEqual(draft.text, "newer\n\none")
            XCTAssertEqual(draft.attachments.count, 2)
            XCTAssertEqual(updates, 1)
            XCTAssertTrue(draft.voiceDraftNeedsReview)
            withExtendedLifetime([observe, live]) {}
        }
    }

    func testUnobservedQuoteSurvivesInactiveEditorSavesUntilItsOwnSessionResumes() throws {
        let store = makeStore()
        let scope = ComposerDraftScopeKey.session("thread")
        store.appendComposerDraftText("Keep", to: scope)
        let old = store.composerDraft(for: scope)
        let selection = store.currentSelectionLease()
        let destination = try XCTUnwrap(store.quoteDestination(for: selection))
        try ConversationQuote(selection: selection).append(to: store, destination: destination, text: "Note", image: attachment)
        store.saveObservedComposerDraft(old, for: scope)
        store.selectedSessionID = "another"
        XCTAssertNil(store.takeUnobservedQuote(for: scope))
        XCTAssertNil(store.takeUnobservedQuote(for: .session("another")))
        store.saveObservedComposerDraft(old, for: .session("another"))
        XCTAssertEqual(store.composerDraft(for: .session("another")), old)
        store.selectedSessionID = "thread"
        let restored = try XCTUnwrap(store.takeUnobservedQuote(for: scope))
        XCTAssertEqual(restored.text, "Keep\n\nNote")
        XCTAssertEqual(restored.attachments.count, 1)
        XCTAssertNil(store.takeUnobservedQuote(for: scope))
        store.saveObservedComposerDraft(old, for: scope)
        XCTAssertEqual(store.composerDraft(for: scope), old)
    }

    func testClearingTheCaptionCanAppendOnlyTheMarkedFrameAndPreserveDraftWhitespace() throws {
        let store = makeStore(runtime: "claude")
        let scope = ComposerDraftScopeKey.session("thread")
        store.saveComposerDraft(.init(text: "still typing ", attachments: [], voiceDraftNeedsReview: false), for: scope)
        let quote = ConversationQuote(selection: store.currentSelectionLease())
        let target = try XCTUnwrap(store.quoteDestination(for: quote.selection))
        XCTAssertThrowsError(try quote.append(to: store, destination: target, text: " "))
        try quote.append(to: store, destination: target, text: " ", image: attachment)
        XCTAssertEqual(store.composerDraft(for: scope).text, "still typing ")
        XCTAssertEqual(store.composerDraft(for: scope).attachments.count, 1)
    }

    func testQuoteRejectsBusyComposerFullDraftInvalidImageOrStaleSelectionWithoutMutation() throws {
        let store = makeStore()
        let scope = ComposerDraftScopeKey.session("thread")
        var draft = ComposerDraftSnapshot(text: "existing", attachments: [], voiceDraftNeedsReview: false)
        store.saveComposerDraft(draft, for: scope)
        let selection = store.currentSelectionLease()
        let destination = try XCTUnwrap(store.quoteDestination(for: selection))
        let quote = ConversationQuote(selection: selection)
        let busy = store.composerQuotePreflights.sink { $0.isBusy = true }
        XCTAssertThrowsError(try quote.append(to: store, destination: destination, text: "note", image: attachment))
        busy.cancel()
        XCTAssertEqual(store.composerDraft(for: scope), draft)
        let huge = PreparedImageAttachment(dataURL: attachment.dataURL, encodedByteCount: 3_000_000, pixelWidth: 1, pixelHeight: 1)
        XCTAssertThrowsError(try quote.append(to: store, destination: destination, text: "note", image: huge))
        XCTAssertEqual(store.composerDraft(for: scope), draft)
        draft.attachments = Array(repeating: .image(url: "existing", detail: .auto), count: ComposerView.maximumImageAttachmentCount)
        store.saveComposerDraft(draft, for: scope)
        XCTAssertThrowsError(try quote.append(to: store, destination: destination, text: "note", image: attachment))
        XCTAssertEqual(store.composerDraft(for: scope), draft)
        store.selectedSessionID = "other"
        XCTAssertThrowsError(try quote.append(to: store, destination: destination, text: "note"))
        XCTAssertFalse(quote.committed)
        XCTAssertEqual(store.composerDraft(for: scope), draft)
        XCTAssertTrue(store.composerDraft(for: .session("other")).isEmpty)
        let readOnly = makeStore(writable: false)
        XCTAssertNil(readOnly.quoteDestination(for: readOnly.currentSelectionLease()))
    }

    func testOutputQuoteExposesOnlyReviewedVisibleLinesAndTheActualExitCode() throws {
        let selection = makeStore().currentSelectionLease()
        let payload = ConversationActivityPayload(category: .runCommand, displayTitle: "Build", status: "failed",
                                                  exitCode: 7, outputByteCount: 80, historyOutputID: "not-a-quote")
        let source = try XCTUnwrap(ConversationOutputQuote(
            payload: payload, visible: "stage A\nCOOKIE=fixture\nstage B", folded: true,
            selection: selection, destination: .draft(images: true)
        ))
        XCTAssertTrue(source.truncated)
        XCTAssertEqual(source.excerpt, "stage A\n[…]\nstage B")
        let text = source.text(for: "stage B")
        XCTAssertTrue(text.contains("7") && text.contains("> stage B"))
        XCTAssertFalse(text.contains("stage A") || text.contains("not-a-quote"))
        XCTAssertNil(ConversationOutputQuote(
            payload: .init(category: .runCommand, displayTitle: "Build", status: "completed", exitCode: 0),
            visible: "ok", folded: false, selection: selection, destination: .draft(images: true)
        ))
    }

    func testAutomaticHTMLCardsRespectCollapseSingleLivePageAndSessionBoundaries() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [])
        let store = makeStore(runtime: "claude", client: client)
        let scope = store.htmlPreviewScope
        let previews = ConversationHTMLPreviews()
        func page(_ path: String) -> HTMLPreviewKey {
            let file = ConversationFileReference(path: path, name: "index.html")
            return HTMLPreviewKey(messageID: "reply", artifact: .file(file, embedded: false), ordinal: 0)
        }
        let outside = page("/other/index.html")
        previews.activate(outside, in: scope, automatic: true)
        XCTAssertNil(previews.player)
        do { _ = try await store.readHTML(.init(key: outside, scope: scope), automatic: true); XCTFail() } catch {}
        XCTAssertFalse(client.requestedFileReadPaths.contains("/other/index.html"))
        let one = page("/project/one/index.html"), two = page("/project/two/index.html")
        previews.activate(one, in: scope, automatic: true)
        let original = try XCTUnwrap(previews.player)
        XCTAssertNil(previews.presented)
        previews.activate(two, in: scope, automatic: true)
        XCTAssertTrue(previews.player === original)
        previews.open(one, in: scope)
        XCTAssertEqual(previews.presented?.id, original.request.id)
        previews.presented = nil
        XCTAssertTrue(previews.player === original)
        previews.collapse(original)
        previews.activate(one, in: scope, automatic: true)
        XCTAssertNil(previews.player)
        let earlier = HTMLPreviewKey(messageID: "older", artifact: two.artifact, ordinal: 0)
        previews.activate(earlier, in: scope, automatic: false)
        previews.activate(one, in: scope, automatic: true)
        XCTAssertEqual(previews.player?.request.key, earlier)
        previews.activate(two, in: scope, automatic: false)
        XCTAssertEqual(previews.player?.request.key, two)
        previews.releaseThumbnails()
        XCTAssertNil(previews.player)
        store.webSocketConnectionGeneration += 1
        XCTAssertFalse(store.canDisplayHTML(original.request))
    }

    func testHTMLRepeatedReferencesRetainIndependentViewsForTheSameVersion() throws {
        let store = makeStore(runtime: "agy")
        let cache = ConversationHTMLPreviews()
        let artifact = HTMLArtifact.file(.init(path: "/project/page.html", name: "page.html"), embedded: true)
        let scope = store.htmlPreviewScope
        let keys = (0...1).map { HTMLPreviewKey(messageID: "first", artifact: artifact, ordinal: $0) }
        for key in keys {
            cache.open(key, in: scope)
            let request = try XCTUnwrap(cache.presented)
            let image = UIImage()
            cache.save(HTMLLastView(version: "shared", title: nil, thumbnail: image, widgetState: nil, scene: key.ordinal),
                       for: request)
            XCTAssertNil(cache.previousImage(for: request, excluding: "shared"))
            cache.presented = nil
        }
        for key in keys { XCTAssertEqual(cache.lastView(key, in: scope)?.scene, key.ordinal) }
    }

    func testHTMLComparisonKeepsOnlyTwoDistinctImagesWithinCurrentScope() throws {
        let store = makeStore()
        let cache = ConversationHTMLPreviews()
        let artifact = HTMLArtifact.file(.init(path: "/project/page.html", name: "page.html"), embedded: false)
        let html = HTMLPreviewKey(messageID: "first", artifact: artifact, ordinal: 0)
        let scope = store.htmlPreviewScope
        cache.open(html, in: scope)
        let request = try XCTUnwrap(cache.presented)
        let a = UIImage(), b = UIImage(), c = UIImage()
        for (version, image) in [("A", a), ("B", b), ("B", b), ("C", c)] {
            cache.save(HTMLLastView(version: version, title: nil, thumbnail: image, widgetState: nil, scene: 1), for: request)
        }
        XCTAssertTrue(cache.previousImage(for: request, excluding: "C") === b)
        XCTAssertTrue(cache.lastView(html, in: scope)?.thumbnail === c)
        cache.presented = nil
        XCTAssertNil(cache.previousImage(for: request, excluding: "C"))
        let next = HTMLPreviewKey(messageID: "next", artifact: artifact, ordinal: 0)
        cache.open(next, in: scope)
        let newRequest = try XCTUnwrap(cache.presented)
        XCTAssertNil(cache.lastView(next, in: scope))
        XCTAssertTrue(cache.previousImage(for: newRequest, excluding: "D") === c)
        cache.releaseThumbnails()
        XCTAssertNil(cache.previousImage(for: newRequest, excluding: "D"))
    }

    func testBoundedHTMLPreviewReadsPassByteLimitAndAbortOversizedStreams() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [])
        let store = makeStore(runtime: "codex", client: client)
        let htmlFile = ConversationFileReference(path: "/project/huge.html", name: "huge.html")
        client.fileReadHandler = { _, _ in
            throw AgentAPIError.server(status: 413, message: "too large")
        }

        let scope = store.htmlPreviewScope
        let htmlKey = HTMLPreviewKey(messageID: "reply", artifact: .file(htmlFile, embedded: false), ordinal: 0)
        do {
            _ = try await store.readHTML(HTMLPreviewRequest(key: htmlKey, scope: scope))
            XCTFail("Expected HTML tooLarge error")
        } catch let error as HTMLPreviewFailure {
            XCTAssertEqual(error, .tooLarge)
        }
        XCTAssertEqual(client.requestedFileReadMaxBytes, [HTMLPreviewDocument.maximumSize])

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BoundedHTMLReadProtocol.self]
        let apiClient = AgentAPIClient(endpoint: "https://bounded.invalid", token: "tok", session: URLSession(configuration: configuration))
        for limit in [1024, 2048] {
            do {
                _ = try await apiClient.readFile(path: "/project/huge.html", maxBytes: limit)
                XCTFail("Expected client streaming cap to abort with 413")
            } catch let AgentAPIError.server(status, _) {
                XCTAssertEqual(status, 413)
            }
            XCTAssertEqual(BoundedHTMLReadProtocol.lastQuery, "max_bytes=\(limit)")
        }
    }

    func testAutoPreviewLifecycleSkipsStreamingFailedAndInterruptedTurns() {
        let earlier = ConversationMessage(stableID: "earlier", turnID: "t0", role: .assistant,
                                          content: "Earlier", sendStatus: .confirmed, turnLifecycle: .completed)
        let completed = ConversationMessage(stableID: "reply-ok", turnID: "t1", role: .assistant,
                                            content: "Ready", sendStatus: .confirmed, turnLifecycle: .completed)
        let legacyCompleted = ConversationMessage(stableID: "reply-legacy", role: .assistant,
                                                  content: "Ready", sendStatus: .confirmed, turnLifecycle: nil)
        let unknownHistory = ConversationMessage(stableID: "reply-unknown", turnID: "t1", role: .assistant,
                                                 content: "Ready", sendStatus: .confirmed, turnLifecycle: .unknown)
        let streaming = ConversationMessage(stableID: "reply-stream", turnID: "t2", role: .assistant,
                                            content: "Partial", sendStatus: .sending, turnLifecycle: .inProgress)
        let confirmedInProgress = ConversationMessage(stableID: "reply-mid", turnID: "t2", role: .assistant,
                                                      content: "Mid", sendStatus: .confirmed, turnLifecycle: .inProgress)
        let failed = ConversationMessage(stableID: "reply-failed", turnID: "t2", role: .assistant,
                                         content: "Partial", sendStatus: .confirmed, turnLifecycle: .failed)
        let interrupted = ConversationMessage(stableID: "reply-stop", turnID: "t2", role: .assistant,
                                              content: "Stopped", sendStatus: .confirmed, turnLifecycle: .interrupted)
        let user = ConversationMessage(turnID: "t3", role: .user, content: "Next")
        let errorCard = ConversationMessage(stableID: "runtime-error:t2", role: .system, kind: .error,
                                            content: "Error", sendStatus: .confirmed)
        let interruptMarker = ConversationMessage(stableID: "reply-legacy-interrupted", itemID: "reply-legacy-interrupted",
                                                  role: .system, kind: .warning,
                                                  content: L10n.text("harness.reply_interrupted"), sendStatus: .confirmed)
        let failedProcess = ConversationProcessGroup(
            messages: [ConversationMessage(turnID: "t1", role: .system, kind: .commandSummary,
                                           content: "swift test", sendStatus: .confirmed, turnLifecycle: .failed)],
            lifecycle: .failed,
            isExpanded: false
        )
        let runningProcess = ConversationProcessGroup(
            messages: [ConversationMessage(turnID: "t2", role: .system, kind: .commandSummary,
                                           content: "swift test", sendStatus: .confirmed, turnLifecycle: .inProgress)],
            lifecycle: .inProgress,
            isExpanded: false
        )
        let turnHint = ConversationMessage(
            stableID: "hint", turnID: "t1", role: .assistant, content: "Next step",
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .toolCall, displayTitle: "Next step", status: "completed",
                turnHint: ConversationTurnHint(kind: .nextStep, recap: "Next step")
            ),
            turnLifecycle: .completed
        )

        XCTAssertEqual(ConversationPreviewTarget.latestReply(in: [.message(earlier), .message(completed)]), "reply-ok")
        XCTAssertEqual(ConversationPreviewTarget.latestReply(in: [.message(legacyCompleted)]), "reply-legacy")
        XCTAssertEqual(ConversationPreviewTarget.latestReply(in: [.message(unknownHistory)]), "reply-unknown")
        XCTAssertEqual(ConversationPreviewTarget.latestReply(in: [.message(completed), .message(turnHint)]), "reply-ok")
        XCTAssertEqual(ConversationPreviewTarget.latestReply(in: [.message(failed), .message(user), .message(completed)]), "reply-ok")

        XCTAssertNil(ConversationPreviewTarget.latestReply(in: []))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.message(completed), .message(user)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.message(earlier), .message(streaming)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.message(earlier), .message(confirmedInProgress)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.message(earlier), .message(failed)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.message(earlier), .message(interrupted)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.message(legacyCompleted), .message(errorCard)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.message(legacyCompleted), .message(interruptMarker)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.message(legacyCompleted), .processGroup(runningProcess)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [.processGroup(failedProcess), .message(ConversationMessage(
            stableID: "reply-same-turn", turnID: "t1", role: .assistant, content: "Done", sendStatus: .confirmed
        ))]))
    }

    func testLiveReducerAndStoreLifecycleEventsControlAutoPreviewTarget() async {
        let reducer = EventReducer()
        let sessionID = "thread"

        func apply(_ event: AgentEvent, to conversation: ConversationStore) async {
            let output = await reducer.reduce(event, fallbackSessionID: sessionID, outputIdleClearDelay: 0)
            for mutation in output.messageMutations {
                switch mutation {
                case .turnLifecycle(let lifecycle, let metadata, let fallback):
                    conversation.updateTurnLifecycle(lifecycle, metadata: metadata, fallbackSessionID: fallback)
                case .assistantDelta(let delta, let metadata, let fallback):
                    conversation.applyAssistantDelta(delta, metadata: metadata, fallbackSessionID: fallback)
                case .completed(let message, let metadata, let fallback):
                    conversation.completeMessage(message, metadata: metadata, fallbackSessionID: fallback)
                case .system(let text, let id, let kind, let metadata):
                    conversation.appendSystem(text, sessionID: id, kind: kind, metadata: metadata)
                case .resolveLatestPendingApproval(let id):
                    conversation.resolveLatestPendingApproval(sessionID: id)
                case .resolveLatestPendingUserInput(let id, let skipped):
                    conversation.resolveLatestPendingUserInput(sessionID: id, skipped: skipped)
                case .markCurrentAssistantCompleted(let metadata, let fallback, let errorMessage):
                    conversation.markCurrentAssistantCompleted(metadata: metadata, fallbackSessionID: fallback, errorMessage: errorMessage)
                }
            }
        }

        func latestTarget(in conversation: ConversationStore) -> String? {
            let rows = ConversationTimelineItemBuilder.items(from: conversation.messages(for: sessionID))
            return ConversationPreviewTarget.latestReply(in: rows)
        }

        func metadata(turnID: String?, messageID: String? = nil, lifecycle: ConversationTurnLifecycle? = nil,
                      error: AgentErrorPayload? = nil) -> AgentEventMetadata {
            AgentEventMetadata(seq: nil, sessionID: sessionID, turnID: turnID, itemID: messageID,
                               messageID: messageID, clientMessageID: nil, revision: nil,
                               createdAt: Date(timeIntervalSince1970: 10),
                               turnLifecycle: lifecycle, turnError: error)
        }

        // 1. Live streaming -> intermediate confirmed message -> normal completion.
        let completedStore = ConversationStore()
        await apply(.turnStarted(metadata(turnID: "turn-ok")), to: completedStore)
        await apply(.assistantDelta(AgentDelta(text: "Check [demo](./demo.html)", role: .assistant, kind: .message),
                                    metadata(turnID: "turn-ok", messageID: "msg-ok")), to: completedStore)
        XCTAssertNil(latestTarget(in: completedStore))
        await apply(.messageCompleted(
            AgentMessage(id: "msg-ok", sessionID: sessionID, turnID: "turn-ok", itemID: "msg-ok",
                         role: .assistant, content: "Check [demo](./demo.html)", sendStatus: .confirmed),
            metadata(turnID: "turn-ok", messageID: "msg-ok")
        ), to: completedStore)
        XCTAssertNil(latestTarget(in: completedStore), "In-progress turn must wait for turn completion")
        await apply(.turnCompleted(metadata(turnID: "turn-ok", lifecycle: .completed)), to: completedStore)
        XCTAssertEqual(latestTarget(in: completedStore), "msg-ok")

        // 2. Live failed turn (with and without error card): sendStatus becomes .confirmed, lifecycle is .failed.
        for includeError in [false, true] {
            let failedStore = ConversationStore()
            await apply(.turnStarted(metadata(turnID: "turn-fail")), to: failedStore)
            await apply(.assistantDelta(AgentDelta(text: "Check [demo](./demo.html)", role: .assistant, kind: .message),
                                        metadata(turnID: "turn-fail", messageID: "msg-fail")), to: failedStore)
            let err = includeError ? AgentErrorPayload(message: "boom", code: nil, retryable: false) : nil
            await apply(.turnCompleted(metadata(turnID: "turn-fail", lifecycle: .failed, error: err)), to: failedStore)
            let assistant = failedStore.messages(for: sessionID).first { $0.role == .assistant }
            XCTAssertEqual(assistant?.sendStatus, .confirmed)
            XCTAssertEqual(assistant?.turnLifecycle, .failed)
            XCTAssertNil(latestTarget(in: failedStore))
        }

        // 3. Live interrupted turn: sendStatus becomes .confirmed, lifecycle is .interrupted.
        let interruptedStore = ConversationStore()
        await apply(.turnStarted(metadata(turnID: "turn-stop")), to: interruptedStore)
        await apply(.assistantDelta(AgentDelta(text: "Check [demo](./demo.html)", role: .assistant, kind: .message),
                                    metadata(turnID: "turn-stop", messageID: "msg-stop")), to: interruptedStore)
        await apply(.turnCompleted(metadata(turnID: "turn-stop", lifecycle: .interrupted)), to: interruptedStore)
        let stoppedAssistant = interruptedStore.messages(for: sessionID).first { $0.role == .assistant }
        XCTAssertEqual(stoppedAssistant?.sendStatus, .confirmed)
        XCTAssertEqual(stoppedAssistant?.turnLifecycle, .interrupted)
        XCTAssertNil(latestTarget(in: interruptedStore))

        // 4. TurnID-less failed/interrupted completion still records lifecycle and blocks auto-preview.
        for lifecycle in [ConversationTurnLifecycle.failed, .interrupted] {
            let store = ConversationStore()
            await apply(.assistantDelta(AgentDelta(text: "Check [demo](./demo.html)", role: .assistant, kind: .message),
                                        metadata(turnID: nil, messageID: "msg-unscoped")), to: store)
            await apply(.turnCompleted(metadata(turnID: nil, messageID: "msg-unscoped", lifecycle: lifecycle)), to: store)
            XCTAssertEqual(store.messages(for: sessionID).first?.turnLifecycle, lifecycle)
            XCTAssertNil(latestTarget(in: store))
        }

        // 5. Standalone runtime .error event without turnID blocks preceding assistant reply.
        let errorEventStore = ConversationStore()
        await apply(.messageCompleted(
            AgentMessage(id: "msg-err", sessionID: sessionID, role: .assistant,
                         content: "Check [demo](./demo.html)", sendStatus: .confirmed),
            metadata(turnID: nil, messageID: "msg-err")
        ), to: errorEventStore)
        await apply(.error(AgentErrorPayload(message: "disconnected", code: nil, retryable: false),
                           metadata(turnID: nil)), to: errorEventStore)
        XCTAssertNil(latestTarget(in: errorEventStore))
    }

    func testHistoryLoadedTurnsControlAutoPreviewTarget() {
        let sessionID = "thread"
        let created = Date(timeIntervalSince1970: 100)

        func latestTarget(for history: [CodexHistoryMessage]) -> String? {
            let store = ConversationStore()
            store.replaceHistorySnapshot(history, sessionID: sessionID)
            let rows = ConversationTimelineItemBuilder.items(from: store.messages(for: sessionID))
            return ConversationPreviewTarget.latestReply(in: rows)
        }

        // Completed history turn (explicit .completed and legacy nil lifecycle) auto-expands.
        let completedHistory = [
            CodexHistoryMessage(id: "u1", role: "user", content: "Build", createdAt: created, turnID: "t1", itemID: "u1", turnLifecycle: .completed),
            CodexHistoryMessage(id: "a1", role: "assistant", content: "[demo](./demo.html)", createdAt: created.addingTimeInterval(1),
                                turnID: "t1", itemID: "a1", turnLifecycle: .completed)
        ]
        XCTAssertEqual(latestTarget(for: completedHistory), "appserver:t1:a1")

        let legacyHistory = [
            CodexHistoryMessage(id: "rollout:1", role: "assistant", content: "[demo](./demo.html)", createdAt: created)
        ]
        XCTAssertEqual(latestTarget(for: legacyHistory), "rollout:1")

        // Failed, interrupted, and in-progress history turns never auto-expand.
        for lifecycle in [ConversationTurnLifecycle.failed, .interrupted, .inProgress] {
            let history = [
                CodexHistoryMessage(id: "u1", role: "user", content: "Build", createdAt: created, turnID: "t1", itemID: "u1", turnLifecycle: lifecycle),
                CodexHistoryMessage(id: "a1", role: "assistant", content: "[demo](./demo.html)", createdAt: created.addingTimeInterval(1),
                                    turnID: "t1", itemID: "a1", turnLifecycle: lifecycle)
            ]
            XCTAssertNil(latestTarget(for: history), "History lifecycle \(lifecycle) must not auto-expand")
        }

        // Harness history failure (assistant has nil lifecycle, trailing system error carries .failed).
        let harnessFailed = [
            CodexHistoryMessage(id: "h-msg-1", role: "assistant", content: "[demo](./demo.html)", createdAt: created, turnID: "h-turn-1"),
            CodexHistoryMessage(id: "runtime-error:h-turn-1", role: "system", kind: .error, content: "Run error",
                                createdAt: created.addingTimeInterval(1), turnID: "h-turn-1", turnLifecycle: .failed)
        ]
        XCTAssertNil(latestTarget(for: harnessFailed))

        // Harness history interruption (assistant has nil lifecycle, followed by interruption marker).
        let harnessInterrupted = [
            CodexHistoryMessage(id: "h-msg-2", role: "assistant", content: "[demo](./demo.html)", createdAt: created, turnID: "h-turn-2"),
            CodexHistoryMessage(id: "h-msg-2-interrupted", role: "system", kind: .warning,
                                content: L10n.text("harness.reply_interrupted"),
                                createdAt: created.addingTimeInterval(1), itemID: "h-msg-2-interrupted", sendStatus: .confirmed)
        ]
        XCTAssertNil(latestTarget(for: harnessInterrupted))
    }

    private var attachment: PreparedImageAttachment {
        PreparedImageAttachment(dataURL: "data:image/jpeg;base64,AA==", encodedByteCount: 1, pixelWidth: 1, pixelHeight: 1)
    }

    private func makeStore(runtime: String = "codex", writable: Bool = true,
                           client: MockSessionStoreClient? = nil) -> SessionStore {
        let store = if let client {
            SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                         logStore: LogStore(), clientFactory: { client })
        } else {
            SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        }
        let date = Date(timeIntervalSince1970: 1)
        let session = AgentSession(id: "thread", projectID: "project", project: "Demo", dir: "/project", title: "Preview",
                                   status: "history", source: runtime, runtimeProvider: runtime, resumeID: "thread",
                                   createdAt: date, updatedAt: date, canAcceptDirectInput: writable)
        store.sessions = [session]
        store.selectedProjectID = "project"
        store.selectedSessionID = "thread"
        return store
    }

    private func presentation(_ text: String, acceptsEmbeds: Bool = true) -> HTMLArtifactPresentation {
        HTMLArtifactPresentation(blocks: MarkdownParser.shared.parse(text).blocks,
                                 references: ConversationFileReferenceDetector.references(in: text),
                                 codexItem: item, workspace: "/project", acceptsEmbeds: acceptsEmbeds)
    }
}

@MainActor
private final class PreviewLoadObserver: NSObject, WKNavigationDelegate {
    let finished = XCTestExpectation(description: "HTML loaded")
    private(set) var error: Error?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished.fulfill()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.error = error
        finished.fulfill()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.error = error
        finished.fulfill()
    }
}

private final class BoundedHTMLReadProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var capturedQuery: String?
    static var lastQuery: String? { lock.withLock { capturedQuery } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.lock.withLock { Self.capturedQuery = request.url?.query }
        let oversized = Data(repeating: UInt8(ascii: "A"), count: 24_000)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: request.url?.query == "max_bytes=1024"
                ? ["Content-Type": "application/json", "Content-Length": "\(oversized.count)"]
                : ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: oversized)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class CodexHTMLAccessTests: XCTestCase {
    private let item = HTMLArtifact.Item(turnID: "turn", itemID: "fixture-answer")!
    private let block = DebugHTMLHistoryTransport.blockID
    private let gateway = URL(string: "wss://preview.invalid/api/app-server/ws?session=fixture")!

    func testCatalogValidatesCompletionAndKeepsGrantsOutOfMessages() throws {
        let descriptor: [String: Any] = [
            "threadId": "codex-preview", "turnId": "turn", "itemId": "fixture-answer",
            "blockId": block, "artifactId": DebugHTMLHistoryTransport.artifactID, "kind": "html", "anchor": 0
        ]
        func decode(_ method: String = "item/completed", text: String = DebugHTMLHistoryTransport.text,
                    blocks: Any = [Any]()) throws -> CodexInboundFrame {
            let event: [String: Any] = [
                "method": method,
                "params": ["threadId": "codex-preview", "turnId": "turn", "item": [
                    "id": "fixture-answer", "type": "agentMessage", "text": text
                ]] as [String: Any],
                "mimiPresentation": ["blocks": blocks]
            ]
            return try JSONDecoder().decode(CodexInboundFrame.self, from: JSONSerialization.data(withJSONObject: event))
        }
        XCTAssertNil(CodexHTMLCatalog(gateway: URL(string: "wss://preview.invalid/api/app-server/ws?runtime=agy")!))
        XCTAssertNil(CodexHTMLCatalog(gateway: URL(string: "wss://preview.invalid/upstream")!))
        var catalog = try XCTUnwrap(CodexHTMLCatalog(gateway: gateway))
        XCTAssertEqual(catalog.binding.count, 64)
        XCTAssertFalse(CodexHTMLCatalog(gateway: gateway)?.binding == catalog.binding)
        for frame in [try decode("item/started", blocks: [descriptor]), try decode(text: "not a block", blocks: [descriptor]),
                      try decode(blocks: [String]()), try decode(blocks: "unknown"),
                      try decode(blocks: Array(repeating: descriptor, count: 33))] {
            catalog.record(frame)
            XCTAssertNil(catalog.access(sessionID: "codex-preview", item: item, blockID: block))
        }
        let frame = try decode(blocks: [descriptor])
        catalog.record(frame)
        XCTAssertNil(catalog.access(sessionID: "another", item: item, blockID: block))
        XCTAssertNotNil(catalog.access(sessionID: "codex-preview", item: item, blockID: block))
        guard case .notification(let notification) = frame.message else { return XCTFail("Expected completion") }
        let bytes = try JSONEncoder().encode(notification)
        XCTAssertNil(bytes.range(of: Data(DebugHTMLHistoryTransport.artifactID.utf8)))
    }

    func testColdHistoryRefreshThenRepeatReadUsesTheIssuedReference() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgyHTMLFixtureProtocol.self]
        let transport = DebugHTMLHistoryTransport()
        let client = DebugHTMLHistoryTransport.makeClient(transport: transport, configuration: configuration,
                                                          project: AgentProject(id: "project", name: "Demo", path: "/project"))
        for _ in 0..<2 {
            let result = try await client.readHTMLVisualization(sessionID: "codex-preview", item: item, blockID: block)
            XCTAssertEqual(result.bytes, Data(DebugHTMLPreviewSample.timer.utf8))
            XCTAssertEqual(transport.historyReads, 1)
        }
        do {
            _ = try await client.readHTMLVisualization(sessionID: "codex-preview", item: item, blockID: String(repeating: "e", count: 32))
            XCTFail("Unknown block should have no access")
        } catch {
            XCTAssertEqual(transport.historyReads, 2)
        }
        await transport.close()
    }

    func testBusyArtifactRetriesOnlyTheBoundRead() async throws {
        let initial = HTMLResponseFixture.busyRequests
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTMLResponseFixture.self]
        let transport = DebugHTMLHistoryTransport()
        let client = DebugHTMLHistoryTransport.makeClient(transport: transport, configuration: configuration,
                                                          project: AgentProject(id: "project", name: "Demo", path: "/project"))
        do {
            _ = try await client.readHTMLVisualization(sessionID: "codex-preview", item: item, blockID: block)
            XCTFail("A busy gateway cannot deliver content")
        } catch {
            XCTAssertEqual(error as? HTMLPreviewFailure, .unavailable)
        }
        // One cold lookup, followed by the two HTTP attempts without another history lookup.
        XCTAssertEqual(transport.historyReads, 1)
        XCTAssertEqual(HTMLResponseFixture.busyRequests - initial, 2)
        await transport.close()
    }

    func testBoundedCodexAndProjectDocumentsKeepTheLastScript() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTMLResponseFixture.self]
        let reader = CodexHTMLReader(configuration: configuration)
        let access = CodexHTMLAccess(binding: String(repeating: "b", count: 64), artifactID: block)
        let oldLimit = 1 << 20
        XCTAssertEqual(HTMLPreviewDocument.maximumSize, 2 << 20)
        for size in [oldLimit - 1, oldLimit, oldLimit + 1, 1_336_509, 2 << 20] {
            let payload = DebugHTMLPreviewSample.paddedTimer(bytes: size)
            XCTAssertEqual(payload.count, size)
            let file = FileReadResponse(path: "/project/timer.html", name: "timer.html", contentType: "text/html",
                                        size: Int64(size), contentBase64: payload.base64EncodedString())
            let project = try HTMLPreviewDocument(file: file)
            let document = try await reader.read(endpoint: "https://size-\(size).invalid", token: "fixture", access: access)
            XCTAssertEqual(project.bytes, payload)
            XCTAssertEqual(document?.bytes, payload)
            XCTAssertEqual(document?.version, project.version)
        }
        let overflow = DebugHTMLPreviewSample.paddedTimer(bytes: (2 << 20) + 1)
        let file = FileReadResponse(path: "/project/timer.html", name: "timer.html", contentType: "text/html",
                                    size: Int64(overflow.count), contentBase64: overflow.base64EncodedString())
        XCTAssertThrowsError(try HTMLPreviewDocument(file: file)) { error in
            XCTAssertEqual(error as? HTMLPreviewFailure, .tooLarge)
        }
        XCTAssertFalse(HTMLPreviewFailure.tooLarge.allowsRetry)
        XCTAssertFalse(HTMLPreviewFailure.hostSizeLimit.allowsRetry)
        XCTAssertTrue(HTMLPreviewFailure.unavailable.allowsRetry)
        XCTAssertTrue(HTMLPreviewFailure.rendering.allowsRetry)
    }

    func testReaderRejectsCorruptionAndUnsupportedStatusWithoutUsingThePageChannel() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTMLResponseFixture.self]
        let reader = CodexHTMLReader(configuration: configuration)
        let access = CodexHTMLAccess(binding: String(repeating: "b", count: 64), artifactID: String(repeating: "a", count: 32))
        let absent = try await reader.read(endpoint: "https://missing.invalid", token: "fixture", access: access)
        XCTAssertNil(absent)
        for (host, expected) in [("large", HTMLPreviewFailure.hostSizeLimit), ("current", .tooLarge),
                                 ("declared", .tooLarge), ("size-2097153", .tooLarge), ("short", .invalid),
                                 ("partial", .invalid), ("redirect", .unavailable),
                                 ("unauthorized", .unavailable), ("wrong-type", .unavailable), ("wrong-version", .invalid)] {
            do {
                _ = try await reader.read(endpoint: "https://\(host).invalid", token: "fixture", access: access)
                XCTFail("Unexpected content")
            } catch {
                XCTAssertEqual(error as? HTMLPreviewFailure, expected)
            }
        }
    }
}

private final class HTMLResponseFixture: URLProtocol {
    private static let lock = NSLock()
    private static var requests = 0
    static var busyRequests: Int { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.path == "/api/artifacts/read", url.query == nil,
              request.httpMethod == "POST", request.value(forHTTPHeaderField: CodexHTMLAccess.header)?.count == 64,
              !request.httpShouldHandleCookies else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let data = Data("test".utf8)
        let version = try! HTMLPreviewDocument(bytes: data).version
        var fields = ["Content-Type": "application/octet-stream", "X-Mimi-Content-Version": version]
        var status = 200
        var body = data
        switch url.host {
        case "agy-preview.invalid":
            Self.lock.withLock { Self.requests += 1 }
            status = 429
        case "missing.invalid": status = 404
        case "large.invalid": status = 413
        case "current.invalid":
            status = 413
            fields["X-Mimi-Artifact-Max-Bytes"] = "2097152"
        case "declared.invalid": fields["Content-Length"] = "2097153"
        case "short.invalid": fields["Content-Length"] = "5"
        case let host? where host.hasPrefix("size-"):
            let size = Int(host.dropFirst(5).prefix(while: { $0.isNumber }))!
            body = DebugHTMLPreviewSample.paddedTimer(bytes: size)
            fields["X-Mimi-Content-Version"] = (try? HTMLPreviewDocument(bytes: body).version) ?? version
            if size == 1_336_509 { fields["Content-Length"] = String(size) }
        case "partial.invalid": body = data.dropLast()
        case "wrong-version.invalid": fields["X-Mimi-Content-Version"] = "unknown"
        case "wrong-type.invalid": fields["Content-Type"] = "text/html"
        case "redirect.invalid": status = 302
        case "unauthorized.invalid": status = 401
        default: status = 500
        }
        let result = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
        client?.urlProtocol(self, didReceive: result, cacheStoragePolicy: .notAllowed)
        for start in stride(from: 0, to: body.count, by: 64 * 1024) {
            client?.urlProtocol(self, didLoad: body.subdata(in: start..<min(body.count, start + 64 * 1024)))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
