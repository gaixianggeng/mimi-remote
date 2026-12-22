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
                       "<viz-calendar></viz-calendar>", "<dash-card></dash-card>", "<script>tweak.addSelect()</script>"] {
            let page = try AgyHTMLPreviewSource(data: Data(source.utf8))
            XCTAssertThrowsError(try page.requireSupportedDependencies(artifact: artifact))
        }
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
        """
        let page = try AgyHTMLPreviewSource(data: Data(demo.utf8))
        XCTAssertNoThrow(try page.requireSupportedDependencies(artifact: artifact))
        XCTAssertFalse(page.usesTailwind)
        XCTAssertTrue(String(decoding: page.document(themeCSS: ""), as: UTF8.self).contains(demo))
        for failure in [#"<img alt=">" src="a.png">"#, "<iframe></iframe>", "<style>@import 'a.css';</style>",
                        "<div style=\"background: url('local.jpg')\"></div>", "<script>import('lib')</script>",
                        "<script type=module>export { line } from 'utils'</script>",
                        "<script type=module>import 'library'</script>", "<script>tweak.addColorPicker()</script>"] {
            let source = try AgyHTMLPreviewSource(data: Data((demo + failure).utf8))
            XCTAssertThrowsError(try source.requireSupportedDependencies(artifact: artifact), failure)
        }
        let duplicate = try AgyHTMLPreviewSource(data: Data("""
        <script src="\(AgyHTMLPreviewSource.scriptURL)" src="\(AgyHTMLPreviewSource.scriptURL)"></script>
        """.utf8))
        XCTAssertFalse(String(decoding: duplicate.document(themeCSS: "", includeTailwind: false),
                              as: UTF8.self).contains("<script"))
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

    private func makeWebView(previous: HTMLLastView? = nil) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(HTMLPreviewBridge.script(restoring: previous, visualization: true))
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 480), configuration: configuration)
    }

    private func loadPreview(_ html: String, previous: HTMLLastView? = nil) async throws -> WKWebView {
        let view = makeWebView(previous: previous)
        let source = try AgyHTMLPreviewSource(data: Data(html.utf8))
        try source.requireSupportedDependencies(artifact: .visualization(item, blockID: block))
        let finished = expectation(description: "HTML loaded")
        let observer = PreviewLoadObserver(finished)
        view.navigationDelegate = observer
        view.loadHTMLString(String(decoding: source.document(themeCSS: ""), as: UTF8.self), baseURL: nil)
        await fulfillment(of: [finished], timeout: 12)
        withExtendedLifetime(observer) { view.navigationDelegate = nil }
        return view
    }

    func testMetadataBoundsAndPrivateStateStayOutOfDraft() throws {
        let control: [String: Any] = ["id": 0, "min": 1, "max": 5, "step": 1, "value": 2, "label": "Height", "unit": "px"]
        func metadata(_ changes: [String: Any] = [:]) throws -> HTMLPreviewMetadata {
            var json: [String: Any] = ["title": "Timer", "scene": 0, "variants": ["Mode B"], "problem": false,
                                       "controls": [control], "saved": #"{"private":"private fixture"}"#]
            json.merge(changes, uniquingKeysWith: { _, new in new })
            return try HTMLPreviewMetadata.decode(String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        }
        XCTAssertThrowsError(try metadata(["controls": [control, control]]))
        XCTAssertThrowsError(try metadata(["problem": true]))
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

    private var attachment: PreparedImageAttachment {
        PreparedImageAttachment(dataURL: "data:image/jpeg;base64,AA==", encodedByteCount: 1, pixelWidth: 1, pixelHeight: 1)
    }

    private func makeStore(runtime: String = "codex", writable: Bool = true) -> SessionStore {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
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
    let finished: XCTestExpectation

    init(_ finished: XCTestExpectation) {
        self.finished = finished
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished.fulfill()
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

    func testReaderRejectsCorruptionAndUnsupportedStatusWithoutUsingThePageChannel() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTMLResponseFixture.self]
        let reader = CodexHTMLReader(configuration: configuration)
        let access = CodexHTMLAccess(binding: String(repeating: "b", count: 64), artifactID: String(repeating: "a", count: 32))
        let absent = try await reader.read(endpoint: "https://missing.invalid", token: "fixture", access: access)
        XCTAssertNil(absent)
        for (host, expected) in [("large", HTMLPreviewFailure.tooLarge), ("partial", .invalid), ("redirect", .unavailable),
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
        case "partial.invalid": body = data.dropLast()
        case "wrong-version.invalid": fields["X-Mimi-Content-Version"] = "unknown"
        case "wrong-type.invalid": fields["Content-Type"] = "text/html"
        case "redirect.invalid": status = 302
        case "unauthorized.invalid": status = 401
        default: status = 500
        }
        let result = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
        client?.urlProtocol(self, didReceive: result, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
