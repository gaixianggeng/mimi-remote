import Foundation
import WebKit

/// This is deliberately pull-only. Page JavaScript has no native message handler, network client or file API.
enum HTMLPreviewBridge {
    static let maximumStateSize = 16_384

    static func script(restoring previous: HTMLLastView?, visualization: Bool) -> WKUserScript {
        let saved = previous?.widgetState?.base64EncodedString() ?? ""
        let setup = """
        const encoded = '\(saved)', initialScene = \(previous?.scene ?? 0);
        const visualization = \(visualization ? "true" : "false");
        """
        return WKUserScript(source: "(() => {\n" + setup + bootstrap + "\n})();",
                            injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    private static let bootstrap = #"""
    let saved = {};
    if (encoded) {
        try { saved = JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(encoded), c => c.charCodeAt(0)))); }
        catch (_) {}
    }
    let scene = 0, variants = [], sliders = [], problem = false, state = saved.widget ?? null;
    const bounded = value => typeof value === "string" ? value.slice(0, 80) : "";
    // An exception during startup may leave a blank page. Once a page is visible,
    // an unrelated handler throwing must not disable capture or state saving.
    let startupError = false;
    const recordError = event => {
        if (event.target === window || event.error || ["SCRIPT","LINK"].includes(event.target?.tagName)) {
            startupError = true;
        }
    };
    addEventListener("error", recordError, true);
    addEventListener("unhandledrejection", recordError);
    if (visualization) {
        window.openai = {
            get widgetState() { return state; },
            async setWidgetState(value) {
                const serialized = JSON.stringify(value);
                if (!serialized || serialized.length > 16384) return;
                state = JSON.parse(serialized);
            }
        };
        window.Tweak = class {
            constructor(config) { this.config = config || {}; }
            addSlider(target, key, options = {}) {
                const {min, max, step = 1} = options, id = sliders.length;
                if (id >= 12 || ![min, max, step, target[key]].every(Number.isFinite) ||
                    max <= min || step <= 0 || (max-min)/step > 10000) { problem = true; return; }
                const set = value => {
                    if (!Number.isFinite(value)) return;
                    target[key] = Math.min(max, Math.max(min, min + Math.round((value-min)/step)*step));
                    this.config.onChange?.();
                };
                sliders.push({id, target, key, container: this.config.container, set, min, max, step,
                              label: bounded(options.label || key), unit: bounded(options.unit)});
                if (saved.values?.[id] !== undefined) set(saved.values[id]);
                return this;
            }
        };
    }
    const select = index => {
        if (Number.isInteger(index) && index >= 0 && index < variants.length) {
            scene = index;
            variants.forEach((el, i) => { el.hidden = i !== index; });
        }
    };
    addEventListener("DOMContentLoaded", () => {
        if (!visualization) return;
        const carousel = document.querySelector(".viz-carousel");
        if (carousel) {
            variants = Array.from(carousel.children).filter(el => el.hasAttribute("data-variant"));
            if (variants.length > 12) { problem = true; return; }
            select(initialScene < variants.length ? initialScene : 0);
        }
        const icons = new Map([["x","×"],["arrow-up","↑"],["maximize-2","⤢"],["pencil-line","✎"],
                               ["quote","❞"],["chevron-down","⌄"],["circle-x","⊗"],["check","✓"]]);
        for (const el of document.querySelectorAll("i[data-lucide]")) {
            if (icons.has(el.dataset.lucide) && !el.textContent) el.textContent = icons.get(el.dataset.lucide);
        }
        if (saved.widget != null) {
            dispatchEvent(new CustomEvent("openai:set_globals", {detail:{globals:{widgetState:state}}}));
        }
    }, {once:true});
    // A deliberate capture may quote short, visibly selected button labels. Never read fields,
    // page storage, arbitrary attributes or widgetState into the editable feedback text.
    const selections = () => {
        const labels = [], viewport = window.visualViewport;
        if (!viewport || !Element.prototype.checkVisibility) return labels;
        const buttons = document.querySelectorAll('button[aria-pressed="true"],button[aria-selected="true"]');
        for (let i = 0; i < Math.min(buttons.length, 24); ++i) {
            const button = buttons[i];
            if (!button.checkVisibility({opacityProperty:true, visibilityProperty:true}) ||
                button.closest('[hidden],[aria-hidden="true"]')) continue;
            const rect = button.getBoundingClientRect();
            if (rect.width < 8 || rect.height < 8 || rect.top < viewport.offsetTop || rect.left < viewport.offsetLeft ||
                rect.bottom > viewport.offsetTop + viewport.height || rect.right > viewport.offsetLeft + viewport.width) continue;
            const center = document.elementFromPoint(rect.left + rect.width/2, rect.top + rect.height/2);
            if (!button.contains(center)) continue;
            const text = button.innerText.trim();
            if (text && text.length <= 40 && !/[\r\n]/.test(text) && !labels.includes(text)) labels.push(text);
            if (labels.length === 4) break;
        }
        return labels;
    };
    const preview = (action, index, value) => {
        if (action === "load") {
            removeEventListener("error", recordError, true);
            removeEventListener("unhandledrejection", recordError);
            if (startupError && !document.body?.innerText.trim() &&
                !document.body?.querySelector("svg,canvas,img,video,audio,input,button,select,textarea")) {
                problem = true;
            }
        }
        if (action === "scene") select(index);
        if (action === "slider" && Number.isInteger(index)) sliders[index]?.set(value);
        const controls = sliders.filter(s => {
            const variant = s.container?.closest?.("[data-variant]");
            return !variant || !variant.hidden;
        }).map(s => ({id:s.id, label:s.label, unit:s.unit, min:s.min, max:s.max, step:s.step, value:s.target[s.key]}));
        const result = {problem, title:bounded(document.title), scene, controls,
                        variants:variants.map(el => bounded(el.dataset.variant))};
        if (action === "capture") result.selections = selections();
        if (action === "save" && visualization && (state !== null || sliders.length)) {
            const serialized = JSON.stringify({widget:state, values:sliders.map(s => s.target[s.key])});
            if (serialized.length <= 16384) result.saved = serialized;
        }
        return JSON.stringify(result);
    };
    Object.defineProperty(window, "__mimiPreview", {value:preview});
    """#
}

struct HTMLPreviewMetadata: Decodable {
    struct Control: Decodable, Identifiable {
        let id: Int
        let label: String
        let unit: String
        let min: Double
        let max: Double
        let step: Double
        let value: Double

        var valid: Bool {
            (0..<12).contains(id) && label.count <= 80 && unit.count <= 80
                && min >= -1e9 && max <= 1e9 && min < max && step > 0 && step <= max - min
                && (max - min) / step <= 10_000 && (min...max).contains(value)
        }
    }

    let title: String
    let scene: Int
    let variants: [String]
    let controls: [Control]
    let selections: [String]?
    let problem: Bool
    let saved: String?

    static func decode(_ raw: Any?) throws -> Self {
        guard let text = raw as? String, text.utf8.count <= 64 * 1_024,
              let value = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              !value.problem, value.title.count <= 80, value.variants.count <= 12,
              value.variants.allSatisfy({ $0.count <= 80 }),
              (0..<max(1, value.variants.count)).contains(value.scene),
              (value.selections?.count ?? 0) <= 4, value.selections?.allSatisfy({ $0.count <= 40 }) != false,
              value.controls.count <= 12, Set(value.controls.map(\.id)).count == value.controls.count,
              value.controls.allSatisfy(\.valid) else { throw HTMLPreviewFailure.rendering }
        return value
    }

    var state: Data? {
        guard let saved, saved.utf8.count <= HTMLPreviewBridge.maximumStateSize,
              let object = try? JSONSerialization.jsonObject(with: Data(saved.utf8)),
              object is [String: Any] else { return nil }
        return Data(saved.utf8)
    }

    var sceneLabel: String? {
        guard variants.indices.contains(scene) else { return nil }
        return HTMLArtifact.cleanLabel(variants[scene])
    }
}

@Observable @MainActor
final class HTMLWebSession {
    @ObservationIgnored weak var webView: WKWebView?
    var inlineHeight: CGFloat = 176
    var metadata: HTMLPreviewMetadata?
    var failure: HTMLPreviewFailure?
    private(set) var retriedStartup = false
    private var revision = 0

    var ready: Bool { metadata != nil && failure == nil }

    // WKWebView's contentSize cannot shrink below its current viewport. Measure
    // the body in an isolated world as well, so switching to a short scene or
    // collapsing a section doesn't leave a screen of empty space in the chat.
    // A single pending read wakes on resize. No script message handler or polling.
    func followInlineSize() async {
        guard ready, let webView else { return }
        let owner = UUID().uuidString
        await withTaskCancellationHandler {
            var prior = -1.0
            while !Task.isCancelled, ready, self.webView === webView {
                let result = try? await webView.callAsyncJavaScript(
                    Self.readInlineHeight, arguments: ["owner": owner, "prior": prior],
                    in: nil, contentWorld: .defaultClient
                )
                guard !Task.isCancelled, self.webView === webView, ready,
                      let height = result as? Double, height.isFinite, height > 0 else { return }
                prior = height
                let scroll = webView.scrollView
                if !scroll.isZooming, scroll.zoomScale <= 1.01 {
                    let measured = min(HTMLWebSurface.maximumHeight, max(64, ceil(height)))
                    if abs(inlineHeight - measured) >= 1 { inlineHeight = measured }
                }
                // A page can continuously animate its layout. Bound native updates.
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
        } onCancel: {
            // The owner may have detached or replaced its view already.
            // End this read on its original page, never on the next preview.
            Task { @MainActor [weak webView] in
                _ = try? await webView?.callAsyncJavaScript(
                    "const s = window.__mimiSize; if (s?.owner === owner) s.stop();",
                    arguments: ["owner": owner], in: nil, contentWorld: .defaultClient
                )
            }
        }
    }

    private static let readInlineHeight = #"""
    window.__mimiSize?.stop();
    const root = document.documentElement, body = document.body;
    if (!root || !body) return null;
    const measure = () => {
        const rect = body.getBoundingClientRect();
        const margin = Math.max(0, parseFloat(getComputedStyle(body).marginBottom) || 0);
        const bottom = Math.max(rect.bottom + margin, rect.top + body.scrollHeight) + scrollY;
        const overflow = root.scrollHeight > root.clientHeight + 1;
        const height = overflow || bottom < 1 ? root.scrollHeight : bottom;
        return Math.ceil(height * (window.visualViewport?.scale || 1));
    };
    const current = measure();
    if (current !== prior) return current;
    return new Promise(resolve => {
        const changed = () => {
            const height = measure();
            if (height !== prior) stop(height);
        };
        const observer = new ResizeObserver(changed);
        function stop(height = null) {
            observer.disconnect();
            window.visualViewport?.removeEventListener("resize", changed);
            delete window.__mimiSize;
            resolve(height);
        }
        window.__mimiSize = {owner, stop};
        observer.observe(body);
        observer.observe(root);
        window.visualViewport?.addEventListener("resize", changed);
    });
    """#

    func contentProcessTerminated(in view: WKWebView) {
        guard webView === view, failure == nil else { return }
        // Invalidate the old bridge before SwiftUI mounts a fresh, isolated view.
        webView = nil
        revision += 1
        guard metadata == nil, !retriedStartup else {
            failure = .rendering
            return
        }
        retriedStartup = true
    }

    func navigationFailed(in view: WKWebView, error: Error) {
        guard webView === view, (error as? URLError)?.code != .cancelled else { return }
        if (error as? WKError)?.code == .webContentProcessTerminated {
            contentProcessTerminated(in: view)
        } else {
            failure = .rendering
        }
    }

    func update(_ action: String = "load", index: Int = 0, value: Double = 0) async {
        guard let webView, value.isFinite else { return }
        revision += 1
        let current = revision
        do {
            let result = try await webView.callAsyncJavaScript(
                """
                const data = window.__mimiPreview(action, index, value);
                return typeof data === "string" && data.length <= 65536 ? data : null;
                """,
                arguments: ["action": action, "index": index, "value": value], in: nil, contentWorld: .page
            )
            guard !Task.isCancelled, self.webView === webView, current == revision else { return }
            metadata = try HTMLPreviewMetadata.decode(result)
        } catch {
            guard !Task.isCancelled, self.webView === webView, current == revision else { return }
            if (error as? WKError)?.code == .webContentProcessTerminated {
                contentProcessTerminated(in: webView)
                return
            }
            guard action != "load", let metadata else {
                failure = .rendering
                return
            }
            // Keep the live pixels, but never attribute stale controls or selections
            // to a snapshot when the page failed to report its current state.
            self.metadata = HTMLPreviewMetadata(title: metadata.title, scene: 0, variants: [], controls: [],
                                                selections: nil, problem: false, saved: nil)
        }
    }

    func snapshot(thumbnail: Bool = false) async throws -> UIImage {
        guard let webView, ready, !webView.bounds.isEmpty else { throw HTMLPreviewFailure.rendering }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        let maxPixels: CGFloat = thumbnail ? 640 : 1_600
        let scale = webView.traitCollection.displayScale
        let size = webView.bounds.size
        let ratio = min(1, maxPixels / (max(size.width, size.height) * max(scale, 1)))
        configuration.snapshotWidth = NSNumber(value: Double(max(1, size.width * ratio)))
        let result = try await webView.takeSnapshot(configuration: configuration)
        guard webView === self.webView, ready, !Task.isCancelled else { throw CancellationError() }
        return result
    }
}
