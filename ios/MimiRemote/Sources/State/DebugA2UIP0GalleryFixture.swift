#if DEBUG
import BasicCatalog
import SwiftUI

/// P0.2 隔离官方 A2UI 表单调试画廊（仅 `#if DEBUG`，通过 `--debug-a2ui-p0-gallery` 启动）。
///
/// 不触发真实网络请求，不污染宿主的 UserDefaults/Keychain，用于人工与 XCUITest 验证：
/// 1. 单选 / 多选 / 滑块三类官方控件及 ≥ 44×44pt 命中区与浅/深色主题；
/// 2. 选项重排、默认值冲突、单位/刻度语义冲突三路合并；
/// 3. 相同 `surfaceId` 多卡隔离与畸形载荷安全降级；
/// 4. 冻结快照预览、取消不改草稿、确认追加且保留既有草稿文本与附件。
@MainActor
struct DebugA2UIP0GalleryFixture: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var isolatedAppStore: AppStore
    @StateObject private var sessionStore: SessionStore
    @StateObject private var formStore = A2UIFormSessionStore()
    @State private var draftVersion: UInt64 = 0

    private let sessionID: SessionID = "a2ui-p0-gallery-session"
    private let messageID = "a2ui-p0-gallery-message"
    private let showAccents = ProcessInfo.processInfo.arguments.contains("--debug-a2ui-accents")

    private var hostScope: HostScope {
        isolatedAppStore.activeHostScope
    }

    private var primaryScope: A2UICardScope {
        A2UICardScope(hostScope: hostScope, sessionID: sessionID, messageID: messageID, blockOrdinal: 0)
    }

    private var sharedScopeA: A2UICardScope {
        A2UICardScope(hostScope: hostScope, sessionID: sessionID, messageID: messageID, blockOrdinal: 1)
    }

    private var sharedScopeB: A2UICardScope {
        A2UICardScope(hostScope: hostScope, sessionID: sessionID, messageID: messageID, blockOrdinal: 2)
    }

    private var malformedScope: A2UICardScope {
        A2UICardScope(hostScope: hostScope, sessionID: sessionID, messageID: messageID, blockOrdinal: 3)
    }

    init() {
        let suiteName = "MimiRemote.DebugA2UIP0Gallery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: DebugA2UIInMemoryKeychain())
        )
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversation,
            logStore: LogStore()
        )

        let project = AgentProject(
            id: "a2ui-p0-project",
            name: "A2UI P0 Workspace",
            path: "/tmp/a2ui-p0-gallery"
        )
        let date = Date(timeIntervalSince1970: 1_785_005_400)
        let session = AgentSession(
            id: "a2ui-p0-gallery-session",
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: L10n.text("ui.debug_a2ui_title"),
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "a2ui-p0-gallery-session",
            createdAt: date,
            updatedAt: date,
            canAcceptDirectInput: true
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id

        if ProcessInfo.processInfo.arguments.contains("--debug-a2ui-existing-draft") {
            let seeded = ComposerDraftSnapshot(
                text: L10n.text("ui.debug_a2ui_existing_draft"),
                attachments: [.image(url: "data:image/jpeg;base64,AA==", detail: .auto)],
                voiceDraftNeedsReview: false
            )
            store.saveComposerDraft(seeded, for: .session(session.id))
        }

        _isolatedAppStore = StateObject(wrappedValue: appStore)
        _sessionStore = StateObject(wrappedValue: store)
    }

    private var currentDraft: ComposerDraftSnapshot {
        _ = draftVersion
        return sessionStore.composerDraft(for: .session(sessionID))
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if showAccents {
                        accentCards
                    } else {
                        headerView(tokens: tokens)
                        draftInspectorCard(tokens: tokens)
                        primaryFormSection(tokens: tokens)
                        sameSurfaceIsolationSection(tokens: tokens)
                        malformedFallbackSection(tokens: tokens)
                    }
                }
                .padding(16)
                .frame(maxWidth: showAccents ? 1_020 : 740, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(tokens.surface)
            .navigationTitle(L10n.text("ui.debug_a2ui_title"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(themeStore.preferredColorScheme)
        .environmentObject(isolatedAppStore)
        .environmentObject(sessionStore)
        .environmentObject(sessionStore.conversationStore)
        .onAppear {
            seedFormsIfNeeded()
        }
        .onReceive(sessionStore.composerDraftAppends) { _ in
            draftVersion &+= 1
        }
    }

    private var accentCards: some View {
        VStack(spacing: 12) {
            Button {
                formStore.load(jsonl: A2UIVisualExamples.accentSample(tint: nil, checklistTint: "#B3583B"), for: sharedScopeA)
            } label: {
                Text(verbatim: "Use theme for first ring")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("a2ui.debug.accent.theme")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 16)], alignment: .leading) {
                A2UIFormCardView(scope: sharedScopeA, formStore: formStore)
                A2UIFormCardView(scope: sharedScopeB, formStore: formStore)
            }
        }
    }

    private func headerView(tokens: ThemeTokens) -> some View {
        Text(L10n.text("ui.debug_a2ui_subtitle"))
            .font(themeStore.uiFont(.footnote))
            .foregroundStyle(tokens.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func draftInspectorCard(tokens: ThemeTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let draft = currentDraft
        return VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("ui.debug_a2ui_draft_section"))
                .font(themeStore.uiFont(.subheadline, weight: .semibold))
                .foregroundStyle(tokens.primaryText)

            Text(verbatim: draft.text.isEmpty ? L10n.text("ui.debug_a2ui_draft_empty") : draft.text)
                .font(themeStore.uiFont(.callout))
                .foregroundStyle(draft.text.isEmpty ? tokens.secondaryText : tokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("a2ui.debug.draftText")

            Text(L10n.plural("ui.debug_a2ui_attachments_count", count: draft.attachments.count))
                .font(themeStore.uiFont(.footnote, weight: .medium))
                .foregroundStyle(tokens.accentText)
                .accessibilityIdentifier("a2ui.debug.attachmentCount")

            HStack(spacing: 10) {
                Button(L10n.text("ui.debug_a2ui_seed_draft")) {
                    let seeded = ComposerDraftSnapshot(
                        text: L10n.text("ui.debug_a2ui_existing_draft"),
                        attachments: [.image(url: "data:image/jpeg;base64,AA==", detail: .auto)],
                        voiceDraftNeedsReview: false
                    )
                    sessionStore.saveComposerDraft(seeded, for: .session(sessionID))
                    draftVersion &+= 1
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .accessibilityIdentifier("a2ui.debug.seedDraft")

                Button(L10n.text("ui.debug_a2ui_clear_draft")) {
                    sessionStore.saveComposerDraft(.empty, for: .session(sessionID))
                    draftVersion &+= 1
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .accessibilityIdentifier("a2ui.debug.clearDraft")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tokens.elevatedSurface, in: shape)
        .overlay {
            shape.strokeBorder(tokens.border, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }

    private func primaryFormSection(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("ui.debug_a2ui_primary_section"))
                .font(themeStore.uiFont(.headline, weight: .semibold))
                .foregroundStyle(tokens.primaryText)

            A2UIFormCardView(scope: primaryScope, formStore: formStore)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button(L10n.text("ui.debug_a2ui_scenario_reorder")) {
                        formStore.load(jsonl: Self.reorderedPrimaryJSONL, for: primaryScope)
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("a2ui.debug.scenario.reorder")

                    Button(L10n.text("ui.debug_a2ui_scenario_default_conflict")) {
                        formStore.load(jsonl: Self.defaultConflictPrimaryJSONL, for: primaryScope)
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("a2ui.debug.scenario.defaultConflict")
                }

                HStack(spacing: 8) {
                    Button(L10n.text("ui.debug_a2ui_scenario_semantic_conflict")) {
                        formStore.load(jsonl: Self.semanticConflictPrimaryJSONL, for: primaryScope)
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("a2ui.debug.scenario.semanticConflict")

                    Button(L10n.text("ui.debug_a2ui_scenario_restore")) {
                        formStore.evict(scope: primaryScope)
                        formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: primaryScope)
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("a2ui.debug.scenario.restore")
                }
            }
        }
    }

    private func sameSurfaceIsolationSection(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("ui.debug_a2ui_isolation_section"))
                .font(themeStore.uiFont(.headline, weight: .semibold))
                .foregroundStyle(tokens.primaryText)

            A2UIFormCardView(scope: sharedScopeA, formStore: formStore)
            A2UIFormCardView(scope: sharedScopeB, formStore: formStore)
        }
    }

    private func malformedFallbackSection(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("ui.debug_a2ui_fallback_section"))
                .font(themeStore.uiFont(.headline, weight: .semibold))
                .foregroundStyle(tokens.primaryText)

            A2UIFormCardView(scope: malformedScope, formStore: formStore)
        }
    }

    private func seedFormsIfNeeded() {
        if showAccents {
            guard formStore.state(for: sharedScopeA) == nil else { return }
            formStore.load(jsonl: A2UIVisualExamples.accentSample(tint: "#23534A", checklistTint: "#B3583B"), for: sharedScopeA)
            formStore.load(jsonl: A2UIVisualExamples.accentSample(tint: "#B3583B", checklistTint: nil), for: sharedScopeB)
            return
        }
        if formStore.state(for: primaryScope) == nil {
            formStore.load(jsonl: A2UIP0Prompt.writableExampleJSONL, for: primaryScope)
        }
        if formStore.state(for: sharedScopeA) == nil {
            formStore.load(jsonl: Self.sharedSurfaceCardJSONL(title: "Card A (sharedForm)", defaultEnv: "staging"), for: sharedScopeA)
        }
        if formStore.state(for: sharedScopeB) == nil {
            formStore.load(jsonl: Self.sharedSurfaceCardJSONL(title: "Card B (sharedForm)", defaultEnv: "staging"), for: sharedScopeB)
        }
        if formStore.state(for: malformedScope) == nil {
            formStore.load(jsonl: Self.malformedJSONL, for: malformedScope)
        }
    }
}

private extension DebugA2UIP0GalleryFixture {
    static let reorderedPrimaryJSONL: String = """
    {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(V10BasicCatalog.catalogURI)","components":[{"id":"root","component":"Column","children":["titleText","hintText","dividerMain","frameworkPicker","featuresPicker","timeoutSlider"]},{"id":"titleText","component":"Text","text":"Confirm rollout plan","variant":"body"},{"id":"hintText","component":"Text","text":"Options were reordered without changing meaning.","variant":"caption"},{"id":"dividerMain","component":"Divider","axis":"horizontal"},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","displayStyle":"chips","options":[{"label":"Mac Catalyst","value":"catalyst"},{"label":"Physical iPad","value":"device"},{"label":"iOS Simulator","value":"simulator"}],"value":{"@path":"/plan/target"}},{"id":"featuresPicker","component":"ChoicePicker","label":"Verification checks","variant":"multipleSelection","displayStyle":"checkbox","options":[{"label":"Dark appearance","value":"dark"},{"label":"UI smoke","value":"ui"},{"label":"Unit tests","value":"unit"}],"value":{"@path":"/plan/checks"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":10,"max":120,"steps":11,"value":{"@path":"/plan/timeoutSeconds"},"@metadata":{"extensions":{"unit":"s"}}}],"dataModel":{"plan":{"target":["simulator"],"checks":["unit","ui"],"timeoutSeconds":60}}}}
    """

    static let defaultConflictPrimaryJSONL: String = """
    {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(V10BasicCatalog.catalogURI)","components":[{"id":"root","component":"Column","children":["titleText","hintText","dividerMain","frameworkPicker","featuresPicker","timeoutSlider"]},{"id":"titleText","component":"Text","text":"Confirm rollout plan","variant":"body"},{"id":"hintText","component":"Text","text":"Default target changed to Mac Catalyst.","variant":"caption"},{"id":"dividerMain","component":"Divider","axis":"horizontal"},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","displayStyle":"chips","options":[{"label":"iOS Simulator","value":"simulator"},{"label":"Physical iPad","value":"device"},{"label":"Mac Catalyst","value":"catalyst"}],"value":{"@path":"/plan/target"}},{"id":"featuresPicker","component":"ChoicePicker","label":"Verification checks","variant":"multipleSelection","displayStyle":"checkbox","options":[{"label":"Unit tests","value":"unit"},{"label":"UI smoke","value":"ui"},{"label":"Dark appearance","value":"dark"}],"value":{"@path":"/plan/checks"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":10,"max":120,"steps":11,"value":{"@path":"/plan/timeoutSeconds"},"@metadata":{"extensions":{"unit":"s"}}}],"dataModel":{"plan":{"target":["catalyst"],"checks":["unit","ui"],"timeoutSeconds":90}}}}
    """

    static let semanticConflictPrimaryJSONL: String = """
    {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(V10BasicCatalog.catalogURI)","components":[{"id":"root","component":"Column","children":["titleText","hintText","dividerMain","frameworkPicker","featuresPicker","timeoutSlider"]},{"id":"titleText","component":"Text","text":"Confirm rollout plan","variant":"body"},{"id":"hintText","component":"Text","text":"Timeout unit switched to minutes.","variant":"caption"},{"id":"dividerMain","component":"Divider","axis":"horizontal"},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","displayStyle":"chips","options":[{"label":"iOS Simulator","value":"simulator"},{"label":"Physical iPad","value":"device"},{"label":"Mac Catalyst","value":"catalyst"}],"value":{"@path":"/plan/target"}},{"id":"featuresPicker","component":"ChoicePicker","label":"Verification checks","variant":"multipleSelection","displayStyle":"checkbox","options":[{"label":"Unit tests","value":"unit"},{"label":"UI smoke","value":"ui"},{"label":"Dark appearance","value":"dark"}],"value":{"@path":"/plan/checks"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":1,"max":10,"steps":9,"value":{"@path":"/plan/timeoutSeconds"},"@metadata":{"extensions":{"unit":"min"}}}],"dataModel":{"plan":{"target":["simulator"],"checks":["unit","ui"],"timeoutSeconds":2}}}}
    """

    static func sharedSurfaceCardJSONL(title: String, defaultEnv: String) -> String {
        """
        {"version":"1.0","createSurface":{"surfaceId":"sharedForm","catalogId":"\(V10BasicCatalog.catalogURI)","components":[{"id":"root","component":"Column","children":["cardTitle","envPicker"]},{"id":"cardTitle","component":"Text","text":"\(title)","variant":"body"},{"id":"envPicker","component":"ChoicePicker","label":"Release lane","variant":"mutuallyExclusive","displayStyle":"chips","options":[{"label":"Staging","value":"staging"},{"label":"Canary","value":"canary"},{"label":"Production","value":"prod"}],"value":{"@path":"/deploy/env"}}],"dataModel":{"deploy":{"env":["\(defaultEnv)"]}}}}
        """
    }

    static let malformedJSONL: String = """
    {"version":"1.0","createSurface":{"surfaceId":"brokenForm","catalogId":"\(V10BasicCatalog.catalogURI)","components":[{"id":"root","component":"Column","children":["badHeading"]},{"id":"badHeading","component":"Text","text":"Invalid h2 heading","variant":"h2"}],"dataModel":{}}}
    """
}

private final class DebugA2UIInMemoryKeychain: KeychainOperating {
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
