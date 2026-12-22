#if DEBUG
import os
import SwiftUI

@MainActor
struct DebugAgyHTMLPreviewFixture: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @StateObject private var store: SessionStore

    init(appStore: AppStore, example: DebugA2UIComparison.Example? = nil,
         source: DebugA2UIComparison.Provider? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgyHTMLFixtureProtocol.self]
        let client = AgentAPIClient(endpoint: "https://agy-preview.invalid", token: "fixture",
                                    session: URLSession(configuration: configuration))
        let args = ProcessInfo.processInfo.arguments
        let provider = source?.rawValue.lowercased() ??
            (args.contains("--debug-html-codex") ? "codex" : (args.contains("--debug-html-claude") ? "claude" : "agy"))
        let project = AgentProject(id: "demo", name: "Synthetic workspace", path: "/tmp/agy-preview-fixture")
        let codex = DebugHTMLHistoryTransport.makeClient(
            transport: DebugHTMLHistoryTransport(), configuration: configuration, project: project
        )
        let conversation = ConversationStore()
        let store = SessionStore(appStore: appStore, conversationStore: conversation, logStore: LogStore(),
                                 clientFactory: {
                                     guard provider == "codex" else { throw URLError(.notConnectedToInternet) }
                                     return codex
                                 },
                                 workspaceHostClientFactory: { client })
        let date = Date(timeIntervalSince1970: 1_785_005_400)
        let session = AgentSession(id: provider + "-preview", projectID: project.id, project: project.name, dir: project.path,
                                   title: L10n.text("ui.debug_html_title"), status: "history",
                                   source: provider, runtimeProvider: provider,
                                   resumeID: provider + "-preview", createdAt: date, updatedAt: date)
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        if ProcessInfo.processInfo.arguments.contains("--debug-html-existing-draft") {
            store.appendComposerDraftText(L10n.text("ui.debug_html_draft"), to: .session(session.id))
        }
        let text: String
        switch provider {
        case _ where example == .native || args.contains("--debug-a2ui-focus"):
            text = L10n.text("ui.a2ui_visual_intro") + "\n\n["
                + L10n.text("ui.debug_html_title") + "](./scene.a2ui.jsonl)\n\n" + L10n.text("ui.a2ui_visual_after")
        case _ where example == .progress || args.contains("--debug-a2ui-progress"):
            text = L10n.text("ui.a2ui_progress_intro") + "\n\n["
                + L10n.text("ui.a2ui_coverage") + "](./progress.a2ui.jsonl)"
        case _ where example == .form || args.contains("--debug-inline-controls"):
            text = L10n.text("ui.a2ui_debug_intro") + "\n\n" + L10n.text("ui.a2ui_debug_summary")
        case "codex": text = DebugHTMLHistoryTransport.text
        case "claude": text = L10n.text("ui.debug_html_claude")
        case "agy" where example == .html:
            text = L10n.text("ui.debug_html_intro") + "\n\n<agent-embed src=\"file://\(AgyHTMLFixtureProtocol.terrainPath)\"></agent-embed>\n\n"
                + L10n.text("ui.debug_html_recommendation")
        default: text = """
        \(L10n.text("ui.debug_html_compare"))

        <agent-embed src="file://\(AgyHTMLFixtureProtocol.path)"></agent-embed>

        \(L10n.format("ui.debug_html_file", AgyHTMLFixtureProtocol.ordinaryPath))
        """
        }
        let notification = CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string(session.id),
            "turnId": .string("turn"),
            "item": .object([
                "type": .string("agentMessage"),
                "id": .string("fixture-answer"),
                "text": .string(text),
                "phase": .string("final_answer")
            ])
        ]))
        var projector = CodexAppServerEventProjector()
        if args.contains("--debug-html-long-history") {
            for index in 1...48 {
                let earlier = CodexAppServerNotification(method: "item/completed", params: .object([
                    "threadId": .string(session.id), "turnId": .string("earlier-\(index)"),
                    "item": .object([
                        "type": .string("agentMessage"), "id": .string("answer-\(index)"),
                        "text": .string(L10n.format("ui.debug_html_history", index)),
                        "phase": .string("final_answer")
                    ])
                ]))
                if case let .messageCompleted(message, metadata) = projector.project(earlier) {
                    conversation.completeMessage(message, metadata: metadata, fallbackSessionID: session.id)
                }
            }
        }
        if args.contains("--debug-html-failed-command") {
            let failure = CodexAppServerNotification(method: "item/completed", params: .object([
                "threadId": .string(session.id), "turnId": .string("turn"),
                "item": .object([
                    "type": .string("commandExecution"), "id": .string("command"), "status": .string("failed"),
                    "command": .string("swift test"), "exitCode": .int(7),
                    "aggregatedOutput": .string("TimerViewTests\nExpected 15 minutes, received 25")
                ])
            ]))
            if case let .processItemCompleted(message, _, metadata) = projector.project(failure) {
                conversation.completeMessage(message, metadata: metadata, fallbackSessionID: session.id)
            }
        }
        if case let .messageCompleted(message, metadata) = projector.project(notification) {
            conversation.completeMessage(message, metadata: metadata, fallbackSessionID: session.id)
        }
        _store = StateObject(wrappedValue: store)
    }

    var body: some View {
        ConversationView()
            // This isolated fixture has no navigation bar above the timeline.
            .clipped()
            .preferredColorScheme(themeStore.preferredColorScheme)
            .environment(\.conversationDetailedTranscript, .constant(ProcessInfo.processInfo.arguments.contains("--debug-html-failed-command")))
            .environmentObject(store)
            .environmentObject(store.conversationStore)
            .onAppear {
                guard store.selectedSession?.runtimeProvider == "codex" else { return }
                let app = store.appStore
                if app.activeHostState.capabilityNegotiation.decision(for: "interactive_artifact_v1") != .enabled {
                    app.replaceCapabilityNegotiation(
                        .init(wasNegotiated: true, declared: ["interactive_artifact_v1"], statuses: []),
                        preserving: app.activeHostState
                    )
                }
            }
    }
}

final class AgyHTMLFixtureProtocol: URLProtocol {
    static let path = "/tmp/agy-preview-fixture/preview.html"
    static let ordinaryPath = "/tmp/agy-preview-fixture/ordinary.html"
    static let timerPath = "/tmp/agy-preview-fixture/timer.html"
    static let controlsPath = "/tmp/agy-preview-fixture/focus.a2ui.jsonl"
    static let terrainPath = "/tmp/agy-preview-fixture/mountain.html"
    static let scenePath = "/tmp/agy-preview-fixture/scene.a2ui.jsonl"
    static let progressPath = "/tmp/agy-preview-fixture/progress.a2ui.jsonl"
    private static let readCount = OSAllocatedUnfairLock(initialState: [String: Int]())

    private static func document(at path: String) -> String {
        let args = ProcessInfo.processInfo.arguments
        let revision = readCount.withLock { counts in
            counts[path, default: 0] += 1
            return counts[path] ?? 1
        }
        switch path {
        case terrainPath:
            return "<script src=\"\(AgyHTMLPreviewSource.scriptURL.absoluteString)\"></script>" + DebugHTMLPreviewSample.timer
        case scenePath:
            if revision.isMultiple(of: 2) {
                return A2UIVisualExamples.focus.replacingOccurrences(of: "#F1D9BC", with: "#B7C7E8")
            }
            return A2UIVisualExamples.focus
        case progressPath: return A2UIVisualExamples.progress
        case Self.path: return Self.html
        case controlsPath:
            if args.contains("--debug-controls-invalid") { return "{}" }
            let updated = revision > 1
            var nodes: [[String: Any]] = [
                ["id": "root", "component": "Column", "children": ["plans", "plan", "duration"]],
                ["id": "plans", "component": "Row", "children": ["aCaption", "bCaption"]],
                ["id": "aCaption", "component": "Text", "text": L10n.text("ui.a2ui_debug_a")],
                ["id": "bCaption", "component": "Text", "text": L10n.text(updated ? "ui.a2ui_debug_b_updated" : "ui.a2ui_debug_b")]
            ]
            if revision > 2 {
                nodes.append(["id": "duration", "component": "Slider", "label": L10n.text("ui.a2ui_example_time"),
                              "min": 5, "max": 60, "steps": 11, "value": 30])
            }
            let update: [String: Any] = [
                "version": "1.0", "updateComponents": ["surfaceId": "focus", "components": nodes] as [String: Any]
            ]
            let data = try! JSONSerialization.data(withJSONObject: update, options: [.sortedKeys])
            return A2UIPrompt.example + "\n" + String(decoding: data, as: UTF8.self)
        case timerPath:
            if args.contains("--debug-html-missing-module") { return #"<script src="./missing-module.js"></script>"# }
            if args.contains("--debug-html-revision"), revision > 1 {
                return DebugHTMLPreviewSample.timer
                    .replacingOccurrences(of: "minutes: 25", with: "minutes: 15")
                    .replacingOccurrences(of: "#214c45", with: "#29304c")
            }
            return DebugHTMLPreviewSample.timer
        default: return "<h1>Ordinary file preview</h1>"
        }
    }

    private static var html: String {
        let script = ProcessInfo.processInfo.arguments.contains("--debug-agy-html-inline-only") ? "" : """
        <script src="\(AgyHTMLPreviewSource.scriptURL.absoluteString)"></script>
        """
        let zoomProbe = ProcessInfo.processInfo.arguments.contains("--debug-agy-html-zoom-probe") ? """
        <input id="zoom-probe" aria-label="Preview zoom" type="text" value="waiting" readonly tabindex="-1"
          style="position:absolute;z-index:1;pointer-events:none;transform-origin:top left;width:76px;font:14px system-ui">
        <script>
        const viewport = window.visualViewport;
        const zoomProbe = document.getElementById('zoom-probe');
        function reportZoom() {
          const scale = viewport.scale;
          zoomProbe.style.left = (viewport.pageLeft + 12 / scale) + 'px';
          zoomProbe.style.top = (viewport.pageTop + 12 / scale) + 'px';
          zoomProbe.style.transform = 'scale(' + (1 / scale) + ')';
          zoomProbe.value = scale.toFixed(3);
        }
        viewport.addEventListener('resize', reportZoom);
        viewport.addEventListener('scroll', reportZoom);
        reportZoom();
        </script>
        """ : ""
        return """
        <!doctype html>
        <html lang="en">
        <head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        \(script)
        <style>
        body { font: 17px system-ui; padding: 24px; }
        h1 { font-size: 24px; font-weight: bold; }
        #static { background: #124191; color: white; padding: 12px; border-radius: 9px; margin: 12px 0; }
        #theme { background: var(--primary, #eeeeee); color: var(--primary-foreground, var(--foreground)); padding: 12px; }
        #toggle { margin: 12px 0; padding: 8px 12px; border: 1px solid currentColor; border-radius: 8px; }
        </style>
        </head>
        <body>
        <h1>Synthetic agy preview</h1>
        <div id="static">Static CSS control</div>
        <div id="grid" class="grid grid-cols-2 gap-4">
          <div id="tailwind-cell" class="rounded-lg bg-fuchsia-600 p-3 text-white">Tailwind A</div>
          <div class="rounded-lg bg-fuchsia-600 p-3 text-white">Tailwind B</div>
        </div>
        <p id="theme">Theme: missing</p>
        <p id="tailwind">Tailwind: pending</p>
        <button id="toggle" type="button">Switch to B</button>
        <p id="plan">Plan A visible</p>
        <a href="https://navigation-probe.invalid/exit">Leave preview</a>
        <script>
        const theme = document.getElementById('theme');
        const rootStyle = getComputedStyle(document.documentElement);
        if (rootStyle.getPropertyValue('--foreground').trim() &&
            getComputedStyle(theme).backgroundColor !== 'rgb(238, 238, 238)' &&
            rootStyle.getPropertyValue('--card-border').trim() &&
            rootStyle.getPropertyValue('--primary-foreground').trim()) {
          theme.textContent = 'Theme: ' + rootStyle.colorScheme;
        }
        const grid = document.getElementById('grid');
        const cell = document.getElementById('tailwind-cell');
        const styleProbe = setInterval(() => {
          if (getComputedStyle(grid).display === 'grid' && getComputedStyle(cell).backgroundColor !== 'rgba(0, 0, 0, 0)') {
            document.getElementById('tailwind').textContent = 'Tailwind: applied';
            clearInterval(styleProbe);
          }
        }, 100);
        setTimeout(() => {
          clearInterval(styleProbe);
          if (document.getElementById('tailwind').textContent === 'Tailwind: pending') {
            const runtime = window.tailwind ? 'loaded' : 'missing';
            document.getElementById('tailwind').textContent = 'Tailwind: ' + runtime;
          }
        }, 5000);
        document.getElementById('toggle').addEventListener('click', () => {
          document.getElementById('plan').textContent = 'Plan B visible';
        });
        </script>
        \(zoomProbe)
        </body>
        </html>
        """
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "agy-preview.invalid",
              request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture",
              let stream = request.httpBody.map({ InputStream(data: $0) }) ?? request.httpBodyStream else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        stream.open()
        defer { stream.close() }
        let input = try? JSONSerialization.jsonObject(with: stream) as? [String: String]
        if url.path == "/api/artifacts/read", input == ["artifactId": DebugHTMLHistoryTransport.artifactID],
           request.value(forHTTPHeaderField: CodexHTMLAccess.header)?.count == 64 {
            let document = try! HTMLPreviewDocument(bytes: Data(DebugHTMLPreviewSample.timer.utf8))
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": "application/octet-stream", "X-Mimi-Content-Version": document.version
            ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: document.bytes)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard url.path == "/api/files/read", let path = input?["path"],
              [Self.path, Self.ordinaryPath, Self.timerPath, Self.controlsPath,
               Self.scenePath, Self.progressPath, Self.terrainPath].contains(path) else {
            client?.urlProtocol(self, didFailWithError: URLError(.noPermissionsToReadFile))
            return
        }
        let content = Data(Self.document(at: path).utf8)
        let data = try! JSONEncoder().encode(FileReadResponse(
            path: path, name: URL(fileURLWithPath: path).lastPathComponent,
            contentType: path.hasSuffix(A2UIDocument.suffix) ? "application/jsonl" : "text/html",
            size: Int64(content.count), contentBase64: content.base64EncodedString()
        ))
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
