import SwiftUI
import WebKit

/// The conversation owns one running page. Both the inline row and the enlarged
/// presentation mount that same WKWebView so ordinary JavaScript state survives.
@Observable @MainActor
final class HTMLPreviewPlayer {
    let request: HTMLPreviewRequest
    let automatic: Bool
    private(set) var session = HTMLWebSession()
    private(set) var surface: HTMLWebSurface?
    private(set) var version = ""
    private var message: String?
    // 页面只请求可选 Tweak 控件时保留已验证的控件与场景；内联和放大预览共用这条提示。
    var notice: String? {
        get {
            let limited = session.metadata?.limited == true ? L10n.text("ui.html_adjust_unavailable") : nil
            if let message, let limited { return message + "\n" + limited }
            return message ?? limited
        }
        set { message = newValue }
    }
    var showsSliders = false
    var reviewing = false
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var deadline: Task<Void, Never>?

    init(request: HTMLPreviewRequest, automatic: Bool) {
        self.request = request
        self.automatic = automatic
    }

    var title: String {
        let label = HTMLArtifact.cleanLabel(session.metadata?.title ?? "")
        return label.isEmpty ? request.artifact.name : label
    }

    func start(in store: SessionStore, previous: HTMLLastView?, tokens: ThemeTokens) {
        guard loading == nil, surface == nil, session.failure == nil, store.canDisplayHTML(request) else { return }
        loading = Task { [weak self, weak store] in
            guard let self, let store else { return }
            await preparePage(store: store, previous: previous, tokens: tokens)
        }
    }

    func retryStartup() {
        guard let old = surface, session.retriedStartup, session.webView == nil, session.failure == nil else { return }
        old.stop()
        surface = HTMLWebSurface(page: old.page, session: session)
    }

    func retry(in store: SessionStore, previous: HTMLLastView?, tokens: ThemeTokens) {
        guard session.failure != nil else { return }
        stop()
        loading = nil
        session = HTMLWebSession()
        notice = nil
        start(in: store, previous: previous, tokens: tokens)
    }

    func stop() {
        deadline?.cancel()
        loading?.cancel()
        surface?.stop()
        surface = nil
    }

    func lastView() async -> HTMLLastView? {
        guard session.ready else { return nil }
        let thumbnail = try? await session.snapshot(thumbnail: true)
        await session.update("save")
        guard let metadata = session.metadata, session.ready, !Task.isCancelled else { return nil }
        return HTMLLastView(version: version, title: title, thumbnail: thumbnail,
                            widgetState: metadata.state,
                            scene: metadata.variants.count > 1 ? metadata.scene : nil)
    }

    private func preparePage(store: SessionStore, previous: HTMLLastView?, tokens: ThemeTokens) async {
        do {
            let document = try await store.readHTML(request, automatic: automatic)
            let restore = previous?.version == document.version ? previous : nil
            let artifact = request.artifact
            let source = try await Task.detached(priority: .userInitiated) {
                let source = try AgyHTMLPreviewSource(data: document.bytes)
                try source.requireSupportedDependencies(artifact: artifact)
                return source
            }.value
            let tailwind = source.usesTailwind && artifact.allowsAgyStyles ? AgyTailwindRuntime.script : nil
            try Task.checkCancellation()
            guard let ruleList = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "MimiAgyHTMLPreview",
                encodedContentRuleList: """
                [
                  {"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},
                  {"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}},
                  {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}},
                  {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}}
                ]
                """
            ) else {
                throw URLError(.cannotLoadFromNetwork)
            }
            try Task.checkCancellation()
            guard store.canDisplayHTML(request), !Task.isCancelled else { return }
            version = document.version
            if source.usesTailwind && tailwind == nil {
                notice = L10n.text("ui.file_preview_agy_styles_unavailable")
            } else if previous != nil, restore == nil {
                notice = L10n.text("ui.html_version_changed")
            } else if let restore, !restore.canRestore {
                notice = L10n.text("ui.html_reloaded")
            }
            let page = AgyHTMLPreviewPage(
                html: source.document(
                    themeCSS: source.isFullPage && !artifact.allowsAgyStyles ? "" : themeCSS(tokens),
                    includeTailwind: tailwind != nil
                ), tailwind: tailwind,
                bridge: HTMLPreviewBridge.script(restoring: restore, visualization: artifact.isVisualization),
                ruleList: ruleList
            )
            surface = HTMLWebSurface(page: page, session: session)
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                guard let self, !session.ready, session.failure == nil else { return }
                session.failure = .rendering
                surface?.stop()
            }
        } catch {
            guard store.canDisplayHTML(request), !Task.isCancelled else { return }
            session.failure = error as? HTMLPreviewFailure ?? .unavailable
        }
    }

    private func themeCSS(_ tokens: ThemeTokens) -> String {
        let isDark = tokens.resolvedScheme == .dark
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        func cssColor(_ color: Color) -> String {
            let uiColor = UIColor(color).resolvedColor(with: traits)
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            uiColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            func channel(_ component: CGFloat) -> Int {
                Int((min(max(component, 0), 1) * 255).rounded())
            }
            return "rgb(\(channel(red)) \(channel(green)) \(channel(blue)) / \(Int((alpha * 100).rounded()))%)"
        }

        return """
        :root {
            color-scheme: \(isDark ? "dark" : "light");
            --background: \(cssColor(tokens.conversationCanvasBackground));
            --foreground: \(cssColor(tokens.conversationPrimaryText));
            --card: \(cssColor(tokens.elevatedSurface));
            --card-background: var(--card);
            --card-foreground: var(--foreground);
            --primary: \(cssColor(tokens.primaryAction));
            --primary-foreground: \(cssColor(tokens.primaryActionForeground));
            --muted: \(cssColor(tokens.surface));
            --muted-foreground: \(cssColor(tokens.conversationSecondaryText));
            --border: \(cssColor(tokens.border));
            --card-border: var(--border);
        }
        html { background-color: var(--background); color: var(--foreground); }
        """
    }
}
