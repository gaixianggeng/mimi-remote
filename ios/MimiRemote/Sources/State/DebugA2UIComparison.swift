#if DEBUG
import BasicCatalog
import SwiftUI

/// Local-only gallery comparing native A2UI scenes, progress slider, basic form,
/// and the isolated HTML preview on the same screen.
@MainActor
struct DebugA2UIComparison: View {
    enum Example: String, CaseIterable {
        case native, html, progress, form

        var title: String {
            switch self {
            case .native: L10n.text("ui.a2ui_native_tab")
            case .html: "HTML"
            case .progress: L10n.text("ui.a2ui_progress_tab")
            case .form: L10n.text("ui.a2ui_simple_tab")
            }
        }
    }

    let appStore: AppStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var example = Example.native

    var body: some View {
        VStack(spacing: 0) {
            Picker(L10n.text("ui.a2ui_samples"), selection: $example) {
                ForEach(Example.allCases, id: \.self) {
                    Text(verbatim: $0.title).tag($0)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 640)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .accessibilityIdentifier("demo.samples")

            Divider()

            switch example {
            case .html:
                DebugAgyHTMLPreviewFixture(appStore: appStore)
            case .native:
                DebugA2UISceneCardHost(jsonl: A2UIVisualExamples.focus, intro: L10n.text("ui.a2ui_visual_intro"))
                    .id("native")
            case .progress:
                DebugA2UISceneCardHost(jsonl: A2UIVisualExamples.progress, intro: L10n.text("ui.a2ui_progress_intro"))
                    .id("progress")
            case .form:
                DebugA2UISceneCardHost(jsonl: A2UIP0Prompt.writableExampleJSONL, intro: L10n.text("ui.debug_a2ui_subtitle"))
                    .id("form")
            }
        }
        .background(themeStore.tokens(for: colorScheme).surface)
    }
}

@MainActor
private struct DebugA2UISceneCardHost: View {
    let jsonl: String
    let intro: String
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var isolatedAppStore: AppStore
    @StateObject private var sessionStore: SessionStore
    @StateObject private var formStore = A2UIFormSessionStore()
    @State private var draftVersion: UInt64 = 0

    private let scope: A2UICardScope

    init(jsonl: String, intro: String) {
        self.jsonl = jsonl
        self.intro = intro
        let suiteName = "MimiRemote.DebugA2UIComparison.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: DebugA2UIComparisonKeychain()))
        let conversation = ConversationStore()
        let store = SessionStore(appStore: appStore, conversationStore: conversation, logStore: LogStore())
        let project = AgentProject(id: "a2ui-scene-project", name: "Synthetic workspace", path: "/tmp/a2ui-scene")
        let session = AgentSession(
            id: "a2ui-scene-session",
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: L10n.text("ui.debug_html_title"),
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "a2ui-scene-session",
            createdAt: Date(timeIntervalSince1970: 1_785_005_400),
            updatedAt: Date(timeIntervalSince1970: 1_785_005_400)
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        self.scope = A2UICardScope(
            hostScope: appStore.activeHostScope,
            sessionID: session.id,
            messageID: "a2ui-scene-message",
            blockOrdinal: 0
        )
        _isolatedAppStore = StateObject(wrappedValue: appStore)
        _sessionStore = StateObject(wrappedValue: store)
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let _ = draftVersion
        let draft = sessionStore.composerDraft(for: .session("a2ui-scene-session")).text
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: intro)
                    .font(themeStore.uiFont(.subheadline))
                    .foregroundStyle(tokens.secondaryText)

                A2UIFormCardView(scope: scope, formStore: formStore)
                    .environmentObject(sessionStore)
                    .environmentObject(themeStore)

                if !draft.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.text("ui.a2ui_review_title"))
                            .font(themeStore.uiFont(.caption, weight: .semibold))
                            .foregroundStyle(tokens.secondaryText)
                        Text(verbatim: draft)
                            .font(.callout.monospaced())
                            .foregroundStyle(tokens.primaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .accessibilityIdentifier("demo.draftPreview")
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            if formStore.state(for: scope) == nil {
                formStore.load(jsonl: jsonl, for: scope)
            }
        }
        .onReceive(sessionStore.composerDraftAppends) { _ in
            draftVersion &+= 1
        }
    }
}
private final class DebugA2UIComparisonKeychain: KeychainOperating {
    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        errSecItemNotFound
    }

    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        errSecItemNotFound
    }

    func add(_ attributes: CFDictionary) -> OSStatus {
        errSecSuccess
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        errSecSuccess
    }
}
#endif
