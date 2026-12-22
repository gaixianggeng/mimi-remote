import XCTest
import UIKit
@testable import MimiRemote

@MainActor
final class A2UIIntegrationTests: XCTestCase {
    private let file = ConversationFileReference(path: "/project/plan.a2ui.jsonl", name: "plan.a2ui.jsonl")

    private var key: HTMLPreviewKey {
        HTMLPreviewKey(messageID: "message", artifact: .controls(file), ordinal: 0)
    }

    private func response(_ content: String = A2UIPrompt.example) -> FileReadResponse {
        let data = Data(content.utf8)
        return .init(path: file.path, name: file.name, contentType: "application/jsonl",
                     size: Int64(data.count), contentBase64: data.base64EncodedString())
    }

    private func fixture(
        _ provider: String = "codex", writable: Bool = true, content: String = A2UIPrompt.example
    ) -> (SessionStore, MockSessionStoreClient) {
        let client = MockSessionStoreClient(projects: [], sessions: [], fileReadResults: [file.path: .success(response(content))])
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                                 logStore: LogStore(), clientFactory: { client })
        let date = Date(timeIntervalSince1970: 1)
        let session = AgentSession(id: "thread", projectID: "project", project: "Demo", dir: "/project", title: "Panel",
                                   status: "history", source: provider, runtimeProvider: provider, resumeID: "thread",
                                   createdAt: date, updatedAt: date, canAcceptDirectInput: writable)
        store.sessions = [session]
        store.selectedProjectID = "project"
        store.selectedSessionID = session.id
        return (store, client)
    }

    private func open(
        _ key: HTMLPreviewKey, in cache: ConversationA2UIPanels, store: SessionStore
    ) async throws -> A2UIPanel {
        let scope = store.htmlPreviewScope
        cache.open(key, in: scope, store: store)
        let panel = try XCTUnwrap(cache.panel(for: key, in: scope))
        let deadline = Date().addingTimeInterval(3)
        while panel.loading && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(panel.loading)
        return panel
    }

    func testVerifiedProjectFilesCannotBecomeHTMLOrReadAcrossAConnectionChange() async throws {
        let (store, client) = fixture()
        let context = store.htmlPreviewScope
        let request = HTMLPreviewRequest(key: key, scope: context)
        let previews = ConversationHTMLPreviews()
        previews.open(key, in: context)
        XCTAssertNil(previews.presented)
        do { _ = try await store.readHTML(request); XCTFail() } catch {}
        XCTAssertTrue(client.requestedFileReadPaths.isEmpty)
        XCTAssertTrue(context.permits(key.artifact))
        XCTAssertFalse(context.permits(.controls(.init(path: "/other/plan.a2ui.jsonl", name: file.name))))
        XCTAssertFalse(fixture("deepseek").0.htmlPreviewScope.permits(key.artifact))
        XCTAssertThrowsError(try A2UIDocument.read(response(), expectedPath: "/other/plan.a2ui.jsonl"))
        XCTAssertThrowsError(try A2UIDocument.read(response(String(repeating: "a", count: 131_073)), expectedPath: file.path))
        let invalid = FileReadResponse(path: file.path, name: file.name, contentType: "", size: 5, contentBase64: "YQ==")
        XCTAssertThrowsError(try A2UIDocument.read(invalid, expectedPath: file.path))
        store.webSocketConnectionGeneration += 1
        do { _ = try await store.readA2UI(request); XCTFail() } catch {}
        XCTAssertTrue(client.requestedFileReadPaths.isEmpty)
    }

    func testOnlyLatestCompletedReplyCanStartAPreview() {
        let reply = ConversationMessage(stableID: "reply", role: .assistant, content: "Ready", sendStatus: .confirmed)
        let earlier = ConversationMessage(role: .assistant, content: "Earlier", sendStatus: .confirmed)
        let user = ConversationMessage(role: .user, content: "Please edit")
        let writing = ConversationMessage(role: .assistant, content: "New", sendStatus: .sending)
        let rows: [ConversationTimelineItem] = [.message(earlier), .message(reply)]
        XCTAssertEqual(ConversationPreviewTarget.latestReply(in: rows), "reply")
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: rows + [.message(user)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: rows + [.message(writing)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: []))
    }

    func testAutomaticCardsRespectCollapseSingleLivePageAndSessionBoundaries() async throws {
        let (store, client) = fixture("claude")
        let scope = store.htmlPreviewScope
        let previews = ConversationHTMLPreviews()
        let controls = previews.controls
        controls.openAutomatically(key, in: scope, store: store)
        let panel = try XCTUnwrap(controls.panel(for: key, in: scope))
        panel.isExpanded = false
        controls.openAutomatically(key, in: scope, store: store)
        XCTAssertFalse(panel.isExpanded)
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
        XCTAssertNil(controls.panel(for: key, in: scope))
        store.webSocketConnectionGeneration += 1
        XCTAssertFalse(store.canDisplayHTML(original.request))
    }

    func testOnlyReviewedSnapshotCanCommitOnceToAnUnchangedDestination() async throws {
        for provider in ["codex", "claude", "agy"] {
            let (store, client) = fixture(provider)
            let cache = ConversationHTMLPreviews()
            let panels = cache.controls
            let scope = ComposerDraftScopeKey.session("thread")
            let draft = ComposerDraftSnapshot(text: "keep", attachments: [.image(url: "image", detail: .auto)],
                                              voiceDraftNeedsReview: false)
            store.saveComposerDraft(draft, for: scope)
            XCTAssertNil(panels.panel(for: key, in: store.htmlPreviewScope))
            XCTAssertTrue(client.requestedFileReadPaths.isEmpty)
            let panel = try await open(key, in: panels, store: store)
            let initial = try XCTUnwrap(panel.form)
            let destination = try XCTUnwrap(store.quoteDestination(for: panel.request.selection))
            let stale = A2UIReview(panel: panel, snapshot: initial, destination: destination)
            panel.form?.set(.number(15), for: initial.surface.fields[1])
            XCTAssertThrowsError(try stale.append(asJSON: false, comment: "", panels: panels, to: store))
            XCTAssertEqual(store.composerDraft(for: scope), draft)
            let current = try XCTUnwrap(panel.form)
            let review = A2UIReview(panel: panel, snapshot: current, destination: destination)
            for _ in 0..<2 { try review.append(asJSON: true, comment: "note", panels: panels, to: store) }
            let result = store.composerDraft(for: scope)
            XCTAssertEqual(result.text, "keep\n\n" + (current.summary(asJSON: true) ?? "") + "\nnote")
            XCTAssertEqual(result.attachments, draft.attachments)
            XCTAssertEqual(client.requestedFileReadPaths, [file.path])
            let pending = A2UIReview(panel: panel, snapshot: current, destination: destination)
            store.webSocketConnectionGeneration += 1
            XCTAssertThrowsError(try pending.append(asJSON: false, comment: "", panels: panels, to: store))
            XCTAssertNil(panels.panel(for: key, in: store.htmlPreviewScope))
            cache.reset()
            XCTAssertNil(panel.form)
        }
    }

    func testAllProvidersReviewAStableClockReadingAndRejectEditsAfterOpeningReview() async throws {
        for provider in ["codex", "claude", "agy"] {
            let (store, client) = fixture(provider, content: A2UIVisualExamples.focus)
            let panels = ConversationA2UIPanels()
            let panel = try await open(key, in: panels, store: store)
            let form = try XCTUnwrap(panel.form)
            let clock = try XCTUnwrap(form.surface.fields.first { $0.id == "clock" })
            let plan = try XCTUnwrap(form.surface.fields.first { $0.id == "plan" })
            let destination = try XCTUnwrap(store.quoteDestination(for: panel.request.selection))
            let draft = ComposerDraftScopeKey.session("thread")
            panel.form?.set(.choices(["b"]), for: plan)
            panel.form?.set(.number(15), for: clock)
            panel.form?.toggleClock(clock.id)
            let active = try XCTUnwrap(panel.form)
            let stale = A2UIReview(panel: panel, snapshot: active, destination: destination)
            panel.form?.resetClock(clock.id)
            XCTAssertThrowsError(try stale.append(asJSON: false, comment: "", panels: panels, to: store))
            XCTAssertTrue(store.composerDraft(for: draft).isEmpty)
            panel.form?.toggleClock(clock.id)
            let timer = try XCTUnwrap(panel.form)
            let review = A2UIReview(panel: panel, snapshot: timer, destination: destination)
            let original = try XCTUnwrap(review.summary(asJSON: false))
            XCTAssertNotEqual(timer.summary(asJSON: false, at: .now.advanced(by: .seconds(7))), original)
            try review.append(asJSON: false, comment: "  keep  ", panels: panels, to: store)
            XCTAssertEqual(store.composerDraft(for: draft).text, original + "\nkeep")
            XCTAssertEqual(client.requestedFileReadPaths, [file.path])
        }
    }

    func testInvalidOrDeletedPanelsCannotQuoteAndMemoryPressureRevokesReview() async throws {
        let broken = fixture(content: "{}").0
        let bad = try await open(key, in: ConversationA2UIPanels(), store: broken)
        XCTAssertNotNil(bad.problem)
        XCTAssertNil(bad.form)
        let store = fixture().0
        let cache = ConversationHTMLPreviews()
        let panel = try await open(key, in: cache.controls, store: store)
        let initial = try XCTUnwrap(panel.form)
        let destination = try XCTUnwrap(store.quoteDestination(for: panel.request.selection))
        let review = A2UIReview(panel: panel, snapshot: initial, destination: destination)
        panel.apply(nil, comparing: nil)
        XCTAssertNil(panel.form)
        XCTAssertNil(panel.previous)
        XCTAssertThrowsError(try review.append(asJSON: false, comment: "", panels: cache.controls, to: store))
        panel.apply(initial.surface, comparing: nil)
        cache.releaseThumbnails()
        XCTAssertThrowsError(try review.append(asJSON: false, comment: "", panels: cache.controls, to: store))
        XCTAssertTrue(store.composerDraft(for: .session("thread")).isEmpty)
        let readOnly = fixture(writable: false).0
        XCTAssertNil(readOnly.quoteDestination(for: readOnly.currentSelectionLease()))
    }

    func testRepeatedMessagesHaveIndependentEditsWithBoundedRetention() async throws {
        let store = fixture().0
        let scope = store.htmlPreviewScope
        let panels = ConversationA2UIPanels()
        let first = try await open(key, in: panels, store: store)
        let original = try XCTUnwrap(first.form)
        first.form?.set(.number(15), for: original.surface.fields[1])
        let update = #"{"version":"1.0","updateDataModel":{"surfaceId":"focus","path":"/hint","value":"ok"}}"#
        let secondVersion = try XCTUnwrap(A2UIDocument.decode(Data((A2UIPrompt.example + "\n" + update).utf8)))
        first.apply(secondVersion, comparing: nil)
        XCTAssertEqual(first.previous?.edits["duration"], .number(15))
        XCTAssertEqual(first.form?.edits["duration"], .number(15))
        for index in 1...8 {
            let next = HTMLPreviewKey(messageID: "new\(index)", artifact: key.artifact, ordinal: 0)
            let second = try await open(next, in: panels, store: store)
            XCTAssertTrue(second.form?.edits.isEmpty == true)
            if index == 1 { XCTAssertEqual(second.previous?.edits["duration"], .number(15)) }
        }
        XCTAssertNil(panels.panel(for: key, in: scope))
        XCTAssertNil(first.form)
        XCTAssertNil(first.previous)
    }

    func testHTMLRepeatedReferencesRetainIndependentViewsForTheSameVersion() throws {
        let store = fixture("agy").0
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
        let store = fixture().0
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

    func testAutomaticOpenQueuesWhileBusyAndDrainsWhenSlotFrees() async throws {
        let (store, client) = fixture("codex")
        let scope = store.htmlPreviewScope
        let panels = ConversationA2UIPanels()
        let first = HTMLPreviewKey(messageID: "m1", artifact: .controls(.init(path: "/project/one.a2ui.jsonl", name: "one.a2ui.jsonl")), ordinal: 0)
        let second = HTMLPreviewKey(messageID: "m2", artifact: .controls(.init(path: "/project/two.a2ui.jsonl", name: "two.a2ui.jsonl")), ordinal: 0)
        let automatic = HTMLPreviewKey(messageID: "m3", artifact: .controls(file), ordinal: 0)

        var continuations: [String: CheckedContinuation<FileReadResponse, Error>] = [:]
        client.fileReadHandler = { [self] path, _ in
            if path == file.path { return response() }
            return try await withCheckedThrowingContinuation { continuation in
                continuations[path] = continuation
            }
        }

        panels.open(first, in: scope, store: store)
        panels.open(second, in: scope, store: store)
        let waitBusy = Date().addingTimeInterval(2)
        while continuations.count < 2 && Date() < waitBusy {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(panels.busy)

        panels.openAutomatically(automatic, in: scope, store: store)
        XCTAssertNil(panels.panel(for: automatic, in: scope))

        let oneData = Data(A2UIPrompt.example.utf8)
        let oneResp = FileReadResponse(path: "/project/one.a2ui.jsonl", name: "one.a2ui.jsonl", contentType: "application/jsonl",
                                       size: Int64(oneData.count), contentBase64: oneData.base64EncodedString())
        continuations.removeValue(forKey: "/project/one.a2ui.jsonl")?.resume(returning: oneResp)

        let deadline = Date().addingTimeInterval(3)
        while (panels.panel(for: automatic, in: scope)?.form == nil) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let opened = try XCTUnwrap(panels.panel(for: automatic, in: scope))
        XCTAssertTrue(opened.isExpanded)
        XCTAssertNotNil(opened.form)

        let twoResp = FileReadResponse(path: "/project/two.a2ui.jsonl", name: "two.a2ui.jsonl", contentType: "application/jsonl",
                                       size: Int64(oneData.count), contentBase64: oneData.base64EncodedString())
        continuations.removeValue(forKey: "/project/two.a2ui.jsonl")?.resume(returning: twoResp)
        panels.reset()
    }

    func testBoundedPreviewReadsPassByteLimitAndAbortOversizedStreams() async throws {
        let (store, client) = fixture("codex")
        let htmlFile = ConversationFileReference(path: "/project/huge.html", name: "huge.html")
        client.fileReadHandler = { _, _ in
            throw AgentAPIError.server(status: 413, message: "too large")
        }

        let scope = store.htmlPreviewScope
        do {
            _ = try await store.readA2UI(HTMLPreviewRequest(key: key, scope: scope))
            XCTFail("Expected A2UI limit error")
        } catch let error as A2UIDocument.Failure {
            XCTAssertEqual(error, .limit)
        }
        let htmlKey = HTMLPreviewKey(messageID: "reply", artifact: .file(htmlFile, embedded: false), ordinal: 0)
        do {
            _ = try await store.readHTML(HTMLPreviewRequest(key: htmlKey, scope: scope))
            XCTFail("Expected HTML tooLarge error")
        } catch let error as HTMLPreviewFailure {
            XCTAssertEqual(error, .tooLarge)
        }
        XCTAssertEqual(client.requestedFileReadMaxBytes, [A2UIDocument.byteLimit, HTMLPreviewDocument.maximumSize])

        let panel = try await open(key, in: ConversationA2UIPanels(), store: store)
        XCTAssertEqual(panel.problem, .large)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BoundedFileReadProtocol.self]
        let apiClient = AgentAPIClient(endpoint: "https://bounded.invalid", token: "tok", session: URLSession(configuration: configuration))
        do {
            _ = try await apiClient.readFile(path: "/project/huge.html", maxBytes: 1024)
            XCTFail("Expected client streaming cap to abort with 413")
        } catch let AgentAPIError.server(status, _) {
            XCTAssertEqual(status, 413)
        }
        XCTAssertEqual(BoundedFileReadProtocol.lastQuery, "max_bytes=1024")
    }
}

private final class BoundedFileReadProtocol: URLProtocol {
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
            headerFields: ["Content-Type": "application/json", "Content-Length": "\(oversized.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: oversized)
        client?.urlProtocolDidFinishLoading(self)
    }
}
