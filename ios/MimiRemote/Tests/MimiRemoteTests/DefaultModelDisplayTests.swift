import XCTest
@testable import MimiRemote

final class DefaultModelDisplayTests: XCTestCase {
    func testInheritedPickerTitleDiffersFromPinnedCatalogTitle() {
        let option = CodexAppServerModelOption(id: "gpt-custom", title: "Custom GPT", isDefault: true)
        let inherited = DefaultModelDisplay.followTitle(for: .codex)
        XCTAssertTrue(inherited.contains("Codex"))
        XCTAssertNotEqual(inherited, option.menuTitle)
        XCTAssertTrue(DefaultModelDisplay.defaultSubtitle(
            for: .codex, allOptions: [option], isRefreshing: false
        ).contains(option.menuTitle))
    }

    func testDisplayMatchesEffectiveDefaultWithoutSavingSelection() throws {
        let suite = "DefaultModelDisplayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = [
            CodexAppServerModelOption(id: "gpt-custom", title: "Custom GPT", isDefault: true),
            CodexAppServerModelOption(id: "opus", title: "Claude Opus 9.2", runtimeProvider: "claude", isDefault: true),
            CodexAppServerModelOption(id: "gemini-4-carbon", title: "Gemini 4 Carbon", runtimeProvider: "agy", isDefault: true),
            CodexAppServerModelOption(id: "deepseek-chat", title: "DeepSeek Chat", provider: "local", runtimeProvider: "deepseek", isDefault: true),
            CodexAppServerModelOption(id: "pi-default", title: "Pi", runtimeProvider: "pi", isDefault: true)
        ]
        for runtime in DefaultModelRuntime.allCases {
            let selection = try XCTUnwrap(DefaultModelPreferences.resolvedSelection(
                for: runtime.rawValue, allOptions: catalog, defaults: defaults
            ))
            XCTAssertEqual(DefaultModelDisplay.title(for: runtime, allOptions: catalog, isRefreshing: false), selection.option.menuTitle)
            var submitted = CodexAppServerTurnOptions.default
            DefaultModelPreferences.applyDefault(for: runtime.rawValue, allOptions: catalog, defaults: defaults, to: &submitted)
            XCTAssertNil(submitted.model)
            XCTAssertNil(submitted.modelProvider)
            XCTAssertEqual(submitted.runtimeProvider, runtime.rawValue)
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
            XCTAssertEqual(DefaultModelDisplay.defaultSubtitle(for: .codex, allOptions: catalog, isRefreshing: false),
                           L10n.format("ui.default_model_current_name", expected.menuTitle))
        }
        XCTAssertNil(DefaultModelDisplay.resolvedDefaultOption(for: .codex, allOptions: [hidden, other]))
    }

    func testHiddenModelDoesNotReturnThroughOfflineFallback() {
        let hidden = CodexAppServerModelOption(id: "gpt-6-astra", hidden: true)
        let candidates = DefaultModelPreferences.options(for: "codex", allOptions: [hidden])
        XCTAssertFalse(candidates.contains { $0.model == hidden.model })
    }

    func testLateCatalogUsesSameEffortAsSettingsUnlessUserSelectedOne() {
        let model = CodexAppServerModelOption(
            id: "gemini", runtimeProvider: "agy", isDefault: true,
            supportedReasoningEfforts: ["medium", "high"], defaultReasoningEffort: "high"
        )
        let layout = ModelReasoningGridCatalog.layout(runtimeProvider: "agy", options: [model])
        let declared = ModelReasoningGridCatalog.preferredDefaultEffort(
            runtimeProvider: "agy", option: model, layout: layout
        )
        XCTAssertEqual(declared, .high)
        XCTAssertEqual(ModelReasoningGridCatalog.normalizedVisibleEffort(
            option: model, current: nil, layout: layout, followsDefault: true
        ), declared)
        XCTAssertEqual(ModelReasoningGridCatalog.normalizedVisibleEffort(
            option: model, current: .medium, layout: layout, followsDefault: true
        ), .medium)
    }

    func testUnknownAndLoadingDoNotInventModels() {
        for runtime in DefaultModelRuntime.allCases {
            XCTAssertEqual(DefaultModelDisplay.title(for: runtime, allOptions: [], isRefreshing: false), L10n.text("ui.default_model_unconfirmed"))
            XCTAssertEqual(DefaultModelDisplay.title(for: runtime, allOptions: [], isRefreshing: true), L10n.text("ui.default_model_loading"))
        }
        XCTAssertEqual(DefaultModelDisplay.title(for: .claude, allOptions: CodexAppServerModelOption.builtInClaudeFallback, isRefreshing: false), L10n.text("ui.default_model_unconfirmed"))
        for alias in ["default", "opus"] {
            let unresolved = CodexAppServerModelOption(id: alias, runtimeProvider: "claude", isDefault: true)
            XCTAssertEqual(DefaultModelDisplay.title(for: .claude, allOptions: [unresolved], isRefreshing: false), L10n.text("ui.default_model_unconfirmed"))
        }
        XCTAssertEqual(DefaultModelDisplay.defaultSubtitle(for: .codex, allOptions: [], isRefreshing: false),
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

    func testFollowChoiceKeepsItsTitleWhileOnlyTheSubtitleChanges() {
        for (runtime, name) in [(DefaultModelRuntime.codex, "Codex"), (.claude, "Claude Code"),
                                (.agy, "Antigravity"), (.deepseek, "DeepSeek")] {
            XCTAssertTrue(DefaultModelDisplay.followTitle(for: runtime).contains(name))
            XCTAssertEqual(DefaultModelDisplay.defaultSubtitle(for: runtime, allOptions: [], isRefreshing: true),
                           L10n.text("ui.default_model_loading"))
            let option = CodexAppServerModelOption(id: "latest", runtimeProvider: runtime.rawValue, isDefault: true)
            XCTAssertEqual(DefaultModelDisplay.defaultSubtitle(for: runtime, allOptions: [option], isRefreshing: false),
                           L10n.format("ui.default_model_current_name", option.menuTitle))
        }
        XCTAssertEqual(DefaultModelDisplay.defaultSubtitle(
            for: .claude, allOptions: CodexAppServerModelOption.builtInClaudeFallback, isRefreshing: false
        ), L10n.text("ui.default_model_unconfirmed"))
    }

    func testNativeDefaultsOutsideGridKeepTheirOwnReasoningEfforts() throws {
        for runtime in [DefaultModelRuntime.agy, .deepseek] {
            var catalog = (0..<3).map {
                CodexAppServerModelOption(id: "model-\($0)", runtimeProvider: runtime.rawValue, supportedReasoningEfforts: ["medium"])
            }
            let last = CodexAppServerModelOption(
                id: "last", runtimeProvider: runtime.rawValue, isDefault: true,
                supportedReasoningEfforts: ["high"], defaultReasoningEffort: "high"
            )
            catalog.append(last)
            let layout = ModelReasoningGridCatalog.layout(runtimeProvider: runtime.rawValue, options: catalog)
            XCTAssertEqual(layout.models.count, 3)
            XCTAssertEqual(ModelReasoningGridCatalog.visibleEfforts(for: last, layout: layout), [.high])
            XCTAssertEqual(DefaultModelDisplay.resolvedDefaultOption(for: runtime, allOptions: catalog), last)
        }
    }
}
