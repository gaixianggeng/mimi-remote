#if DEBUG
import Foundation

/// Synthetic input. Exercises the real WS history decoder, HTTP read, renderer and composer
/// without needing a running computer or referring to a developer's workspace.
final class DebugHTMLHistoryTransport: CodexAppServerTransport {
    static let blockID = String(repeating: "c", count: 32)
    static let artifactID = String(repeating: "d", count: 32)
    static let text = """
    \(L10n.text("ui.debug_html_intro"))

    <mimi-visualization id="\(blockID)"></mimi-visualization>

    \(L10n.text("ui.debug_html_recommendation"))
    """
    private let channel = AsyncStream<String>.makeStream()
    private(set) var historyReads = 0

    static func makeClient(
        transport: DebugHTMLHistoryTransport, configuration: URLSessionConfiguration, project: AgentProject
    ) -> CodexAppServerSessionAPIClient {
        let config = CodexAppServerConfigResponse(
            gatewayWSURL: "wss://agy-preview.invalid/api/app-server/ws",
            runtime: .init(type: "codex", transport: "local", managed: true, gatewayAvailable: true,
                           upstreamConfigured: true, running: true, initialized: true, pendingRequests: 0),
            projects: [project], policy: .init(allowedMethods: ["thread/items/list"], projectsSource: "fixture")
        )
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "https://agy-preview.invalid", token: "fixture", transportFactory: { transport },
            htmlReader: CodexHTMLReader(configuration: configuration), requestTimeout: 3, initialConfig: config
        )
        return CodexAppServerSessionAPIClient(runtime: runtime)
    }

    func connect(url: URL, token: String) async throws {}
    func receive() async throws -> String? {
        var iterator = channel.stream.makeAsyncIterator()
        return await iterator.next()
    }
    func close() async { channel.continuation.finish() }

    func send(_ text: String) async throws {
        guard let request = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let id = request["id"] else { return }
        var frame: [String: Any] = ["id": id, "result": [String: Any]()]
        if request["method"] as? String == "thread/items/list",
           let params = request["params"] as? [String: Any],
           params["threadId"] as? String == "codex-preview", params["turnId"] as? String == "turn" {
            historyReads += 1
            let item = ["id": "fixture-answer", "type": "agentMessage", "text": Self.text, "phase": "final_answer"]
            let entry: [String: Any] = ["turnId": "turn", "item": item]
            frame["result"] = ["data": [entry], "nextCursor": NSNull()] as [String: Any]
            let block: [String: Any] = ["kind": "html", "anchor": 0, "threadId": "codex-preview", "turnId": "turn",
                                        "itemId": "fixture-answer", "blockId": Self.blockID, "artifactId": Self.artifactID]
            frame["mimiPresentation"] = ["blocks": [block]]
        }
        channel.continuation.yield(String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self))
    }
}

enum DebugHTMLPreviewSample {
    // Padding before the script makes the interactive timer prove the tail arrived intact.
    static func paddedTimer(bytes: Int) -> Data {
        let padding = max(0, bytes - timer.utf8.count - 7)
        return Data(("<!--" + String(repeating: " ", count: padding) + "-->" + timer).utf8)
    }

    // The simulator can replay a standalone, offline test page from its own temp directory.
    static func selectedPage() throws -> Data {
        let arguments = ProcessInfo.processInfo.arguments
        #if targetEnvironment(simulator)
        if arguments.contains("--debug-html-sample") {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("preview-fixture.html")
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            return try file.read(upToCount: HTMLPreviewDocument.maximumSize + 1) ?? Data()
        }
        #endif
        if let flag = arguments.firstIndex(of: "--debug-html-bytes"), arguments.indices.contains(flag + 1),
           let size = Int(arguments[flag + 1]), (1...HTMLPreviewDocument.maximumSize + 1).contains(size) {
            return paddedTimer(bytes: size)
        }
        return Data(timer.utf8)
    }

    // Keep translated strings in text and attributes, outside executable JavaScript.
    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static let timer = #"""
    <title>\#(escaped(L10n.text("ui.debug_html_title")))</title>
    <style>
      * { box-sizing: border-box }
      body { margin: 0; padding: clamp(16px, 5vw, 56px); background: #f8f6f1; color: #183c38; font: 16px system-ui }
      main { margin: auto; max-width: 600px }
      .face { position: relative; min-height: 230px; border-radius: 24px; overflow: hidden; background: linear-gradient(#f6dbbc, #fff0d6); }
      svg { position: absolute; inset: auto 0 0; width: 100% }
      .dial { width: 156px; height: 156px; border-radius: 50%; margin: 20px auto 82px;
              position: relative; border: 1px solid #264e4644; background: #fff8df90;
              box-shadow: 0 0 0 6px #fff9e865; display: grid; place-content: center; text-align: center }
      strong { display: block; font: 600 42px system-ui; font-variant-numeric: tabular-nums; letter-spacing: -2px }
      small { font-weight: 600; letter-spacing: 3px; margin-bottom: 6px }
      div[role=group] { display: flex; gap: 10px; margin: 18px 0 }
      button { flex: 1; border: 1px solid #183c3820; background: #fff; color: inherit;
               min-height: 44px; padding: 10px 2px; font: 500 16px system-ui; border-radius: 20px }
      button[aria-pressed=true] { background: #21544c; color: #fff }
      h2 { margin: 0; font-size: 24px }
      p { color: #527069; line-height: 1.6 }
      @media (max-width: 460px) {
        .face { min-height: 0 }
        .dial { margin: 14px auto 40px }
        div[role=group] { margin: 12px 0 }
        p { font-size: 14px; margin: 12px 0 0 }
      }
    </style>
    <main class="viz-carousel">
      <section data-variant="\#(escaped(L10n.text("ui.debug_html_timer")))">
        <div class="face">
          <svg viewBox="0 0 600 185" aria-hidden="true">
            <circle cx="96" cy="105" r="41" fill="#ed955a"/>
            <path d="M0 80 L92 110 L150 92 L332 160 L446 89 L472 92 L600 22 V185 H0" fill="#d6b399"/>
            <path d="M0 95 L88 111 L160 138 L332 166 L468 114 L489 116 L600 56 V185 H0" fill="#8da49b"/>
            <path d="M0 104 L82 146 L205 160 L318 174 L500 128 L600 95 V185 H0" fill="#51786f"/>
            <path d="M0 143 L29 140 L44 105 L59 147 L98 152 L110 130 L122 159 L315 180 L530 144 L550 113 L565 133 L600 126 V185 H0" fill="#214c45"/>
          </svg>
          <div class="dial">
            <small>\#(escaped(L10n.text("ui.debug_html_focus")))</small>
            <strong id="time" data-size-label="\#(escaped(L10n.text("ui.debug_html_digit_size")))"></strong>
          </div>
        </div>
        <div role="group">
          <button id="a">\#(escaped(L10n.format("ui.debug_html_plan", "A")))</button>
          <button id="b">\#(escaped(L10n.format("ui.debug_html_plan", "B")))</button>
        </div>
        <div role="group" id="durations">
          <button id="short">\#(escaped(L10n.plural("ui.minutes_count", count: 15)))</button>
          <button id="normal">\#(escaped(L10n.plural("ui.minutes_count", count: 25)))</button>
        </div>
        <p id="hint" data-a="\#(escaped(L10n.text("ui.debug_html_hint_a")))"
           data-b="\#(escaped(L10n.text("ui.debug_html_hint_b")))"></p>
      </section>
      <section data-variant="\#(escaped(L10n.text("ui.debug_html_rest")))" hidden>
        <h2>\#(escaped(L10n.text("ui.debug_html_stretch")))</h2><p>\#(escaped(L10n.text("ui.debug_html_break_hint")))</p>
      </section>
    </main>
    <script>
      const byId = id => document.getElementById(id)
      const model = window.openai?.widgetState || {plan: "A", minutes: 25, note: "private fixture"}
      function render() {
        byId("time").textContent = model.minutes + ":00"
        byId("a").setAttribute("aria-pressed", model.plan === "A")
        byId("b").setAttribute("aria-pressed", model.plan === "B")
        byId("short").setAttribute("aria-pressed", model.minutes === 15)
        byId("normal").setAttribute("aria-pressed", model.minutes === 25)
        byId("durations").style.display = model.plan === "B" ? "flex" : "none"
        const hint = byId("hint")
        hint.textContent = model.plan === "A" ? hint.dataset.a : hint.dataset.b
        window.openai?.setWidgetState(model)
      }
      byId("a").onclick = () => { model.plan = "A"; render() }
      byId("b").onclick = () => { model.plan = "B"; render() }
      byId("short").onclick = () => { model.minutes = 15; render() }
      byId("normal").onclick = () => { model.minutes = 25; render() }
      render()
      if (window.Tweak) {
        const style = {size: 42}
        new Tweak({container: byId("time"), onChange: () => byId("time").style.fontSize = style.size + "px"})
          .addSlider(style, "size", {min: 28, max: 48, step: 1, label: byId("time").dataset.sizeLabel, unit: "px"})
      }
    </script>
    """#
}
#endif
