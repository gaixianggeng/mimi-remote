import XCTest
@testable import MimiRemote

final class DefaultModelDisplayTests: XCTestCase {
    func testInheritedPickerTitleDiffersFromPinnedCatalogTitle() {
        let option = CodexAppServerModelOption(id: "gpt-custom", title: "Custom GPT", isDefault: true)
        let inherited = DefaultModelDisplay.inheritedTitle(for: .codex, allOptions: [option], isRefreshing: false)
        XCTAssertEqual(inherited, L10n.format("ui.default_model_inherited_name", option.menuTitle))
        XCTAssertTrue(inherited.contains(option.menuTitle))
        XCTAssertNotEqual(inherited, option.menuTitle)
    }

    func testDisplayMatchesEffectiveDefaultWithoutSavingSelection() throws {
        let suite = "DefaultModelDisplayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = [
            CodexAppServerModelOption(id: "gpt-custom", title: "Custom GPT", isDefault: true),
            CodexAppServerModelOption(id: "opus", title: "Claude Opus 9.2", runtimeProvider: "claude", isDefault: true),
            CodexAppServerModelOption(id: "gemini-4-carbon", title: "Gemini 4 Carbon", runtimeProvider: "agy", isDefault: true),
            CodexAppServerModelOption(id: "deepseek-chat", title: "DeepSeek Chat", provider: "local", runtimeProvider: "deepseek", isDefault: true)
        ]
        for runtime in DefaultModelRuntime.allCases {
            let selection = try XCTUnwrap(DefaultModelPreferences.resolvedSelection(
                for: runtime.rawValue, allOptions: catalog, defaults: defaults
            ))
            XCTAssertEqual(DefaultModelDisplay.title(for: runtime, allOptions: catalog, isRefreshing: false), selection.option.menuTitle)
            var submitted = CodexAppServerTurnOptions.default
            DefaultModelPreferences.applyDefault(for: runtime.rawValue, allOptions: catalog, defaults: defaults, to: &submitted)
            XCTAssertEqual(submitted.model, runtime == .codex ? nil : selection.option.model)
            XCTAssertNil(defaults.string(forKey: DefaultModelPreferences.modelOptionIDKey(for: runtime.rawValue)))
        }
    }

    func testCodexDefaultUsesVisibleCatalogOrderAndSurvivesRollout() {
        let old = CodexAppServerModelOption(id: "gpt-6-astra", title: "GPT-6-Astra")
        let current = CodexAppServerModelOption(id: "gpt-6.3-astra", title: "GPT-6.3-Astra", isDefault: true)
        let future = CodexAppServerModelOption(id: "future", title: "Future")
        let hidden = CodexAppServerModelOption(id: "hidden", isDefault: true, hidden: true)
        let other = CodexAppServerModelOption(id: "other", runtimeProvider: "claude", isDefault: true)
        for (catalog, expected) in [
            ([old, current], current), ([current, old], current), ([hidden, other, future, old], future)
        ] {
            XCTAssertEqual(DefaultModelDisplay.title(for: .codex, allOptions: catalog, isRefreshing: false), expected.menuTitle)
            XCTAssertEqual(ModelReasoningGridCatalog.effectiveModelID(
                selectedModelID: nil, options: catalog.filter { $0.runtimeProvider != "claude" }
            ), expected.model)
            XCTAssertEqual(DefaultModelDisplay.codexDefaultSubtitle(allOptions: catalog, isRefreshing: false),
                           L10n.format("ui.default_model_current_name", expected.menuTitle))
        }
        XCTAssertNil(DefaultModelDisplay.resolvedDefaultOption(for: .codex, allOptions: [hidden, other]))
    }

    func testUnknownAndLoadingDoNotInventModels() {
        for runtime in [DefaultModelRuntime.codex, .claude, .deepseek] {
            XCTAssertEqual(DefaultModelDisplay.title(for: runtime, allOptions: [], isRefreshing: false), L10n.text("ui.default_model_unconfirmed"))
            XCTAssertEqual(DefaultModelDisplay.title(for: runtime, allOptions: [], isRefreshing: true), L10n.text("ui.default_model_loading"))
        }
        XCTAssertEqual(DefaultModelDisplay.title(for: .claude, allOptions: CodexAppServerModelOption.builtInClaudeFallback, isRefreshing: false), L10n.text("ui.default_model_unconfirmed"))
        for alias in ["default", "opus"] {
            let unresolved = CodexAppServerModelOption(id: alias, runtimeProvider: "claude", isDefault: true)
            XCTAssertEqual(DefaultModelDisplay.title(for: .claude, allOptions: [unresolved], isRefreshing: false), L10n.text("ui.default_model_unconfirmed"))
        }
        XCTAssertEqual(DefaultModelDisplay.codexDefaultSubtitle(allOptions: [], isRefreshing: false),
                       L10n.text("ui.default_model_unconfirmed"))
    }

    func testOverviewSummaryFormatsConfirmedModelAndEffortInSingleLine() {
        let astra = CodexAppServerModelOption(
            id: "gpt-6-astra",
            title: "GPT-6 Astra",
            isDefault: true,
            supportedReasoningEfforts: ["low", "medium", "high", "xhigh"],
            defaultReasoningEffort: "medium"
        )
        let luna = CodexAppServerModelOption(
            id: "gpt-6-luna",
            title: "GPT-6 Luna",
            supportedReasoningEfforts: ["low", "medium", "high", "xhigh"],
            defaultReasoningEffort: "medium"
        )
        let opus = CodexAppServerModelOption(
            id: "claude-opus-4-6",
            title: "Claude Opus 4.6",
            provider: "anthropic",
            runtimeProvider: "claude",
            isDefault: true,
            supportedReasoningEfforts: ["medium", "high", "xhigh", "max"],
            defaultReasoningEffort: "high"
        )
        let haiku = CodexAppServerModelOption(
            id: "claude-haiku-4-5",
            title: "Claude Haiku 4.5",
            provider: "anthropic",
            runtimeProvider: "claude",
            isDefault: false,
            supportedReasoningEfforts: []
        )

        let inheritedWithCustomEffort = DefaultModelDisplay.overviewSummary(
            for: .codex,
            modelOptionID: "",
            reasoningEffortRawValue: "xhigh",
            allOptions: [astra, luna],
            isRefreshing: false
        )
        XCTAssertEqual(inheritedWithCustomEffort, "GPT-6 Astra · Extra High")
        XCTAssertFalse(inheritedWithCustomEffort.contains("（"))
        XCTAssertFalse(inheritedWithCustomEffort.contains("("))

        let pinnedWithEffort = DefaultModelDisplay.overviewSummary(
            for: .codex,
            modelOptionID: luna.id,
            reasoningEffortRawValue: "high",
            allOptions: [astra, luna],
            isRefreshing: false
        )
        XCTAssertEqual(pinnedWithEffort, "GPT-6 Luna · High")

        let providerModelWithEffort = DefaultModelDisplay.overviewSummary(
            for: .claude,
            modelOptionID: "",
            reasoningEffortRawValue: "",
            allOptions: [opus, haiku],
            isRefreshing: false
        )
        XCTAssertEqual(providerModelWithEffort, "Claude Opus 4.6 · High")
        XCTAssertFalse(providerModelWithEffort.contains("anthropic"))

        let modelWithoutEfforts = DefaultModelDisplay.overviewSummary(
            for: .claude,
            modelOptionID: haiku.id,
            reasoningEffortRawValue: "",
            allOptions: [opus, haiku],
            isRefreshing: false
        )
        XCTAssertEqual(modelWithoutEfforts, "Claude Haiku 4.5")
    }

    func testOverviewSummaryUsesCleanFollowDefaultForUnconfirmedModels() {
        let followDefault = L10n.text("ui.default_model_follow_default")
        let unconfirmed = L10n.text("ui.default_model_unconfirmed")

        let pending = DefaultModelDisplay.overviewSummary(
            for: .codex, modelOptionID: "codex@pinned", reasoningEffortRawValue: "",
            allOptions: [], isRefreshing: false
        )
        XCTAssertEqual(pending, unconfirmed)

        let claudeOfflineDefault = DefaultModelDisplay.overviewSummary(
            for: .claude,
            modelOptionID: "",
            reasoningEffortRawValue: "",
            allOptions: CodexAppServerModelOption.builtInClaudeFallback,
            isRefreshing: false
        )
        XCTAssertEqual(claudeOfflineDefault, "\(followDefault) · High")
        XCTAssertFalse(claudeOfflineDefault.contains(unconfirmed))
        XCTAssertFalse(claudeOfflineDefault.contains("（"))

        let claudeOfflineCustomEffort = DefaultModelDisplay.overviewSummary(
            for: .claude,
            modelOptionID: "",
            reasoningEffortRawValue: "xhigh",
            allOptions: CodexAppServerModelOption.builtInClaudeFallback,
            isRefreshing: false
        )
        XCTAssertEqual(claudeOfflineCustomEffort, "\(followDefault) · Extra High")

        for runtime in [DefaultModelRuntime.agy, .deepseek] {
            let unconfirmedSummary = DefaultModelDisplay.overviewSummary(
                for: runtime,
                modelOptionID: "",
                reasoningEffortRawValue: "",
                allOptions: [],
                isRefreshing: false
            )
            XCTAssertEqual(unconfirmedSummary, followDefault)

            let loadingSummary = DefaultModelDisplay.overviewSummary(
                for: runtime,
                modelOptionID: "",
                reasoningEffortRawValue: "",
                allOptions: [],
                isRefreshing: true
            )
            XCTAssertEqual(loadingSummary, L10n.text("ui.default_model_loading"))
        }
    }

    func testDetailDefaultRowTitleDistinguishesConfirmedFromUnconfirmed() {
        let option = CodexAppServerModelOption(id: "gpt-custom", title: "Custom GPT", isDefault: true)
        XCTAssertEqual(
            DefaultModelDisplay.detailDefaultRowTitle(for: .codex, allOptions: [option], isRefreshing: false),
            L10n.text("ui.default_model_follow_codex")
        )
        XCTAssertEqual(
            DefaultModelDisplay.detailDefaultRowTitle(
                for: .claude,
                allOptions: CodexAppServerModelOption.builtInClaudeFallback,
                isRefreshing: false
            ),
            L10n.text("ui.default_model_follow_default")
        )
        XCTAssertEqual(
            DefaultModelDisplay.detailDefaultRowTitle(for: .deepseek, allOptions: [], isRefreshing: true),
            L10n.text("ui.default_model_loading")
        )
    }
}
