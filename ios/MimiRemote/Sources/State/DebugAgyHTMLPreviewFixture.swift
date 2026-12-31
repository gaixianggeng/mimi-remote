#if DEBUG
import os
import SwiftUI

@MainActor
struct DebugAgyHTMLPreviewFixture: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @StateObject private var store: SessionStore

    init(appStore: AppStore) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgyHTMLFixtureProtocol.self]
        let client = AgentAPIClient(endpoint: "https://agy-preview.invalid", token: "fixture",
                                    session: URLSession(configuration: configuration))
        let args = ProcessInfo.processInfo.arguments
        let provider = args.contains("--debug-html-codex") ? "codex" : (args.contains("--debug-html-claude") ? "claude" : "agy")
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
        case "codex": text = DebugHTMLHistoryTransport.text
        case "claude":
            let second = args.contains("--debug-html-pair") ? "\n\n[Timer 2](./ordinary.html)" : ""
            text = L10n.text("ui.debug_html_claude") + second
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
    private static let readCount = OSAllocatedUnfairLock(initialState: 0)

    private static func document(at path: String) throws -> Data {
        let args = ProcessInfo.processInfo.arguments
        let revision = readCount.withLock { count in count += 1; return count }
        switch path {
        case Self.path: return Data(Self.html.utf8)
        case timerPath:
            if args.contains("--debug-html-missing-module") { return Data(#"<script src="./missing-module.js"></script>"#.utf8) }
            if args.contains("--debug-html-revision"), revision > 1 {
                return Data(DebugHTMLPreviewSample.timer
                    .replacingOccurrences(of: "minutes: 25", with: "minutes: 15")
                    .replacingOccurrences(of: "#214c45", with: "#29304c").utf8)
            }
            return try DebugHTMLPreviewSample.selectedPage()
        default:
            if args.contains("--debug-html-pair") { return try DebugHTMLPreviewSample.selectedPage() }
            return Data("<h1>Ordinary file preview</h1>".utf8)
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
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--debug-html-legacy-limit") {
                respond(url, status: 413)
            } else if args.contains("--debug-html-offline-once"),
                      Self.readCount.withLock({ count in count += 1; return count }) == 1 {
                respond(url, status: 503)
            } else if let content = try? DebugHTMLPreviewSample.selectedPage(), !content.isEmpty {
                if let document = try? HTMLPreviewDocument(bytes: content) {
                    respond(url, status: 200, headers: [
                        "Content-Type": "application/octet-stream", "X-Mimi-Content-Version": document.version
                    ], data: document.bytes)
                } else {
                    respond(url, status: 413, headers: ["X-Mimi-Artifact-Max-Bytes": String(HTMLPreviewDocument.maximumSize)])
                }
            } else {
                respond(url, status: 500)
            }
            return
        }
        guard url.path == "/api/files/read", let path = input?["path"],
              [Self.path, Self.ordinaryPath, Self.timerPath].contains(path) else {
            client?.urlProtocol(self, didFailWithError: URLError(.noPermissionsToReadFile))
            return
        }
        guard let content = try? Self.document(at: path) else {
            respond(url, status: 500)
            return
        }
        if let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "max_bytes" })?.value,
           let limit = Int(raw), content.count > limit {
            respond(url, status: 413)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try! encoder.encode(FileReadResponse(
            path: path, name: URL(fileURLWithPath: path).lastPathComponent, contentType: "text/html",
            size: Int64(content.count), contentBase64: content.base64EncodedString()
        ))
        respond(url, status: 200, headers: ["Content-Type": "application/json"], data: data)
    }

    private func respond(_ url: URL, status: Int, headers: [String: String] = [:], data: Data = Data()) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
