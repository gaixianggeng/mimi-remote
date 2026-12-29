import BasicCatalog
import XCTest
@testable import MimiRemote

@MainActor
final class A2UIFormValidatorTests: XCTestCase {
    private let basicCatalogURI = V10BasicCatalog.catalogURI

    func testP0PromptExampleAndBilingualInstructionsPassStrictValidation() throws {
        let document = try A2UIFormValidator.validate(jsonl: A2UIP0Prompt.writableExampleJSONL)

        XCTAssertEqual(document.surfaceID, "planOptions")
        XCTAssertEqual(
            document.contentVersion,
            A2UIFormValidator.sha256Hex(of: Data(A2UIP0Prompt.writableExampleJSONL.utf8))
        )
        XCTAssertEqual(document.fields.map(\.id), ["frameworkPicker", "featuresPicker", "timeoutSlider"])
        XCTAssertEqual(document.fields.map(\.path), ["/plan/target", "/plan/checks", "/plan/timeoutSeconds"])
        XCTAssertEqual(document.fields[0].defaultValue, .single("simulator"))
        XCTAssertEqual(document.fields[1].defaultValue, .multi(["unit", "ui"]))
        XCTAssertEqual(document.fields[2].defaultValue, .number(60))
        XCTAssertEqual(
            document.fields[2].kind,
            .slider(min: 10, max: 120, steps: 11, unit: "s")
        )

        let enPrompt = A2UIP0Prompt.visiblePrompt(for: .english)
        let zhPrompt = A2UIP0Prompt.visiblePrompt(for: .simplifiedChinese)
        XCTAssertNotEqual(enPrompt, zhPrompt)
        XCTAssertTrue(enPrompt.contains(A2UIP0Prompt.writableExampleJSONL))
        XCTAssertTrue(zhPrompt.contains(A2UIP0Prompt.writableExampleJSONL))
        XCTAssertTrue(enPrompt.contains("@path"))
        XCTAssertTrue(zhPrompt.contains("@path"))
        XCTAssertTrue(enPrompt.contains(".a2ui.jsonl"))
        XCTAssertTrue(zhPrompt.contains(".a2ui.jsonl"))
        XCTAssertTrue(enPrompt.contains("Markdown"))
        XCTAssertTrue(zhPrompt.contains("Markdown"))
        XCTAssertTrue(enPrompt.hasSuffix("\n\nRequest: "))
        XCTAssertTrue(zhPrompt.hasSuffix("\n\n我的需求："))
    }

    func testInteractiveGenerationAndRedoPromptsMatchP0ContractInBothLanguages() throws {
        let document = try A2UIFormValidator.validate(jsonl: A2UIP0Prompt.writableExampleJSONL)
        XCTAssertEqual(document.surfaceID, "planOptions")

        for (language, suffix) in [(AppLanguage.english, "\n\nRequest: "), (.simplifiedChinese, "\n\n我的需求：")] {
            let prompt = A2UIP0Prompt.generationPrompt(for: language)
            XCTAssertTrue(prompt.contains(A2UIP0Prompt.writableExampleJSONL))
            XCTAssertTrue(prompt.hasSuffix(suffix))
            for term in ["A2UI 1.0", ".a2ui.jsonl", ".html", "Markdown", "@path", "dataModel", "ChoicePicker", "Slider"] {
                XCTAssertTrue(prompt.contains(term), "Missing \(term) in \(language)")
            }
            // 统一入口仅内嵌基础 P0 示例，不在此提示词中无 schema 承诺 P1a 视觉扩展组件。
            XCTAssertFalse(prompt.contains("ProgressRing"))
            XCTAssertFalse(prompt.contains("Countdown"))

            let redo = A2UIP0Prompt.redoHTMLPrompt(for: language)
            for term in ["UTF-8", ".html", "CSS", "JavaScript", "Markdown"] {
                XCTAssertTrue(redo.contains(term), "Missing \(term) in redo \(language)")
            }
        }
    }

    func testPhoneDefaultsAreSharedOnlyByTheHTMLChoices() {
        for language in [AppLanguage.english, .simplifiedChinese] {
            let english = language == .english
            let prompt = A2UIP0Prompt.generationPrompt(for: language)
            let options = prompt.components(separatedBy: "\n• ")
            XCTAssertEqual(options.count, 4)
            guard options.count == 4 else { continue }
            XCTAssertTrue(options[0].hasPrefix(english ? "Use the format I request" : "请按我指定的格式交付"))
            XCTAssertTrue(options[1].contains("Markdown"))
            XCTAssertTrue(options[2].contains(".html"))
            XCTAssertTrue(options[3].contains("A2UI 1.0"))

            let guidance = L10n.text("ui.a2ui_html_guidance", language: language)
            let redo = A2UIP0Prompt.redoHTMLPrompt(for: language)
            XCTAssertTrue(options[2].hasSuffix(guidance))
            XCTAssertTrue(redo.hasSuffix(guidance))
            for other in [options[1], options[3], A2UIP0Prompt.visiblePrompt(for: language)] {
                XCTAssertFalse(other.contains("device-width"))
            }
            let terms = english
                ? ["platform", "prototype", "By default", "before scrolling", "light and dark", "easy-to-tap", "Aim for"]
                : ["平台", "原型", "默认", "首屏", "深浅色", "易点", "尽量"]
            for term in terms + ["device-width", "360–430", "SVG", "1 MiB"] {
                XCTAssertTrue(guidance.contains(term), "Missing \(term) in \(language)")
            }
            for request in [prompt, redo] {
                XCTAssertTrue(request.contains("(./result.html)"))
                XCTAssertTrue(request.contains(english ? "no external resources or host APIs" : "不依赖外部资源或宿主功能"))
            }
        }
    }

    func testValidationFailureCanRedoAsHTMLPolicyExcludesOversizedPayloads() {
        XCTAssertFalse(A2UIValidationFailure.payloadTooLarge(actualBytes: 200_000, limitBytes: 131_072).canRedoAsHTML)
        XCTAssertFalse(A2UIValidationFailure.lineTooLarge(lineNumber: 1, actualBytes: 70_000, limitBytes: 65_536).canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.emptyPayload.canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.malformedJSON(lineNumber: 1).canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.disallowedComponent("Button").canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.actionOrChecksNotAllowed.canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.sendDataModelNotAllowed.canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.visualBudgetExceeded.canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.invalidVisualDefinition(componentID: "ring").canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.hiddenEditableInput(componentID: "slider").canRedoAsHTML)
        XCTAssertTrue(A2UIValidationFailure.invalidVisualReference(componentID: "ring").canRedoAsHTML)
    }

    func testRealCodexReleaseCheckPayloadsPassStrictValidation() throws {
        // 真实真机 QA 产物 1（camelCase surfaceId、steps:110、unit:"s"、空多选 checks:[]、中文标签）。
        let camelCasePayload = #"{"version":"1.0","createSurface":{"surfaceId":"releaseCheck","catalogId":"https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json","components":[{"id":"root","component":"Column","children":["titleText","hintText","dividerMain","environmentPicker","checksPicker","timeoutSlider"]},{"id":"titleText","component":"Text","text":"发布前检查","variant":"body"},{"id":"hintText","component":"Text","text":"选择目标环境，勾选检查项，并调整超时时长。","variant":"caption"},{"id":"dividerMain","component":"Divider","axis":"horizontal"},{"id":"environmentPicker","component":"ChoicePicker","label":"目标环境","variant":"mutuallyExclusive","displayStyle":"chips","options":[{"label":"模拟器","value":"simulator"},{"label":"iPad","value":"ipad"},{"label":"Mac","value":"mac"}],"value":{"@path":"/release/environment"}},{"id":"checksPicker","component":"ChoicePicker","label":"发布检查项","variant":"multipleSelection","displayStyle":"checkbox","options":[{"label":"单测","value":"unit"},{"label":"真机","value":"device"},{"label":"视觉","value":"visual"},{"label":"文案","value":"copy"}],"value":{"@path":"/release/checks"}},{"id":"timeoutSlider","component":"Slider","label":"超时时长（秒）","min":10,"max":120,"steps":110,"value":{"@path":"/release/timeoutSeconds"},"@metadata":{"extensions":{"unit":"s"}}}],"dataModel":{"release":{"environment":["simulator"],"checks":[],"timeoutSeconds":60}}}}"#
        let first = try A2UIFormValidator.validate(jsonl: camelCasePayload)
        XCTAssertEqual(first.surfaceID, "releaseCheck")
        XCTAssertEqual(first.fields.count, 3)
        XCTAssertEqual(first.fields[0].defaultValue, .single("simulator"))
        XCTAssertEqual(first.fields[1].defaultValue, .multi([]))
        XCTAssertEqual(first.fields[2].defaultValue, .number(60))
        XCTAssertEqual(first.fields[2].kind, .slider(min: 10, max: 120, steps: 110, unit: "s"))

        // 真实真机 QA 产物 2（带连字符 surfaceId "release-check"、Text 省略 variant 默认 body、steps:110 无 unit）。
        let hyphenPayload = #"{"version":"1.0","createSurface":{"surfaceId":"release-check","catalogId":"https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json","components":[{"id":"root","component":"Column","children":["title","environment","checks","timeout"]},{"id":"title","component":"Text","text":"发布前检查表单"},{"id":"environment","component":"ChoicePicker","label":"目标环境","variant":"mutuallyExclusive","displayStyle":"chips","options":[{"label":"模拟器","value":"simulator"},{"label":"iPad","value":"ipad"},{"label":"Mac","value":"mac"}],"value":{"@path":"/environment"}},{"id":"checks","component":"ChoicePicker","label":"检查清单","variant":"multipleSelection","displayStyle":"checkbox","options":[{"label":"单测","value":"unit_tests"},{"label":"真机","value":"device"},{"label":"视觉","value":"visual"},{"label":"文案","value":"copy"}],"value":{"@path":"/checks"}},{"id":"timeout","component":"Slider","label":"超时时长（秒，10–120）","min":10,"max":120,"steps":110,"value":{"@path":"/timeoutSeconds"}}],"dataModel":{"environment":["simulator"],"checks":[],"timeoutSeconds":30}}}"#
        let second = try A2UIFormValidator.validate(jsonl: hyphenPayload)
        XCTAssertEqual(second.surfaceID, "release-check")
        XCTAssertEqual(second.fields.count, 3)
        XCTAssertEqual(second.fields[0].defaultValue, .single("simulator"))
        XCTAssertEqual(second.fields[1].defaultValue, .multi([]))
        XCTAssertEqual(second.fields[2].defaultValue, .number(30))
        XCTAssertEqual(second.fields[2].kind, .slider(min: 10, max: 120, steps: 110, unit: nil))
    }

    func testMultiLineValidPayloadUpdatesComponentsAndDataModelAtomically() throws {
        // 多行 `.a2ui.jsonl`：第 1 行创建空组件 surface + 初始 dataModel，
        // 第 2 行 `updateComponents` 写入完整组件树，第 3 行 `updateDataModel` 覆盖默认值。
        let jsonl = """
        {"version":"1.0","createSurface":{"surfaceId":"multiLineForm","catalogId":"\(basicCatalogURI)","dataModel":{"deploy":{"lane":["staging"]}}}}
        {"version":"1.0","updateComponents":{"surfaceId":"multiLineForm","components":[{"id":"root","component":"Column","children":["title","lanePicker"]},{"id":"title","component":"Text","text":"Deploy settings","variant":"body"},{"id":"lanePicker","component":"ChoicePicker","label":"Lane","variant":"mutuallyExclusive","options":[{"label":"Staging","value":"staging"},{"label":"Prod","value":"prod"}],"value":{"@path":"/deploy/lane"}}]}}
        {"version":"1.0","updateDataModel":{"surfaceId":"multiLineForm","path":"/deploy/lane","value":["prod"]}}
        """

        let document = try A2UIFormValidator.validate(jsonl: jsonl)
        XCTAssertEqual(document.fields.count, 1)
        XCTAssertEqual(document.fields[0].defaultValue, .single("prod"))
    }

    func testMultiSelectEmptyInitialValueIsAllowed() throws {
        let jsonl = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["checks"]}"#,
                #"{"id":"checks","component":"ChoicePicker","label":"Checks","variant":"multipleSelection","options":[{"label":"Unit","value":"unit"},{"label":"UI","value":"ui"}],"value":{"@path":"/form/checks"}}"#,
            ],
            dataModel: #"{"form":{"checks":[]}}"#
        )

        let document = try A2UIFormValidator.validate(jsonl: jsonl)
        XCTAssertEqual(document.fields.first?.defaultValue, .multi([]))
    }

    func testRejectsLiteralInputValuesAndInvalidBindingPaths() {
        let literalPicker = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["picker"]}"#,
                #"{"id":"picker","component":"ChoicePicker","label":"Mode","variant":"mutuallyExclusive","options":[{"label":"Fast","value":"fast"}],"value":["fast"]}"#,
            ],
            dataModel: "{}"
        )
        assertValidationError(literalPicker, expected: .literalInputValueNotAllowed(componentID: "picker"))

        let literalSlider = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["retries"]}"#,
                #"{"id":"retries","component":"Slider","label":"Retries","min":0,"max":5,"value":2}"#,
            ],
            dataModel: "{}"
        )
        assertValidationError(literalSlider, expected: .literalInputValueNotAllowed(componentID: "retries"))

        let relativePath = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["retries"]}"#,
                #"{"id":"retries","component":"Slider","label":"Retries","min":0,"max":5,"value":{"@path":"retries"}}"#,
            ],
            dataModel: #"{"retries":2}"#
        )
        assertValidationError(relativePath, expected: .invalidBindingPath(componentID: "retries", path: "retries"))

        let parentTraversalPath = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["retries"]}"#,
                #"{"id":"retries","component":"Slider","label":"Retries","min":0,"max":5,"value":{"@path":"/a/../retries"}}"#,
            ],
            dataModel: #"{"retries":2}"#
        )
        assertValidationError(
            parentTraversalPath,
            expected: .invalidBindingPath(componentID: "retries", path: "/a/../retries")
        )
    }

    func testRejectsWrongDataModelTypesAndOutOfBoundsValues() {
        // 字符串 "75%" 不得被宽松强转为滑块数值。
        let stringSlider = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["pct"]}"#,
                #"{"id":"pct","component":"Slider","label":"Percentage","min":0,"max":100,"value":{"@path":"/pct"}}"#,
            ],
            dataModel: #"{"pct":"75%"}"#
        )
        assertValidationError(stringSlider, expected: .invalidSliderInitialValue(componentID: "pct"))

        let outOfRangeSlider = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["pct"]}"#,
                #"{"id":"pct","component":"Slider","label":"Percentage","min":10,"max":50,"value":{"@path":"/pct"}}"#,
            ],
            dataModel: #"{"pct":80}"#
        )
        assertValidationError(outOfRangeSlider, expected: .invalidSliderInitialValue(componentID: "pct"))

        let badRangeSlider = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["pct"]}"#,
                #"{"id":"pct","component":"Slider","label":"Percentage","min":50,"max":10,"value":{"@path":"/pct"}}"#,
            ],
            dataModel: #"{"pct":20}"#
        )
        assertValidationError(badRangeSlider, expected: .invalidSliderRangeOrSteps(componentID: "pct"))

        let fractionalStepsSlider = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["pct"]}"#,
                #"{"id":"pct","component":"Slider","label":"Percentage","min":0,"max":10,"steps":2.5,"value":{"@path":"/pct"}}"#,
            ],
            dataModel: #"{"pct":5}"#
        )
        assertValidationError(fractionalStepsSlider, expected: .invalidSliderRangeOrSteps(componentID: "pct"))

        let excessiveStepsSlider = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["pct"]}"#,
                #"{"id":"pct","component":"Slider","label":"Percentage","min":0,"max":100,"steps":10001,"value":{"@path":"/pct"}}"#,
            ],
            dataModel: #"{"pct":50}"#
        )
        assertValidationError(excessiveStepsSlider, expected: .invalidSliderRangeOrSteps(componentID: "pct"))

        let maxAllowedStepsSlider = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["pct"]}"#,
                #"{"id":"pct","component":"Slider","label":"Percentage","min":0,"max":100,"steps":10000,"value":{"@path":"/pct"}}"#,
            ],
            dataModel: #"{"pct":50}"#
        )
        XCTAssertNoThrow(try A2UIFormValidator.validate(jsonl: maxAllowedStepsSlider))

        let wrongPickerType = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["picker"]}"#,
                #"{"id":"picker","component":"ChoicePicker","label":"Lane","variant":"mutuallyExclusive","options":[{"label":"A","value":"a"}],"value":{"@path":"/lane"}}"#,
            ],
            dataModel: #"{"lane":"a"}"#
        )
        assertValidationError(wrongPickerType, expected: .invalidChoicePickerInitialValue(componentID: "picker"))

        let emptySingleSelect = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["picker"]}"#,
                #"{"id":"picker","component":"ChoicePicker","label":"Lane","variant":"mutuallyExclusive","options":[{"label":"A","value":"a"},{"label":"B","value":"b"}],"value":{"@path":"/lane"}}"#,
            ],
            dataModel: #"{"lane":[]}"#
        )
        assertValidationError(emptySingleSelect, expected: .invalidChoicePickerInitialValue(componentID: "picker"))

        let multiSelectedOnSingleSelect = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["picker"]}"#,
                #"{"id":"picker","component":"ChoicePicker","label":"Lane","variant":"mutuallyExclusive","options":[{"label":"A","value":"a"},{"label":"B","value":"b"}],"value":{"@path":"/lane"}}"#,
            ],
            dataModel: #"{"lane":["a","b"]}"#
        )
        assertValidationError(multiSelectedOnSingleSelect, expected: .invalidChoicePickerInitialValue(componentID: "picker"))

        let unknownOptionValue = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["picker"]}"#,
                #"{"id":"picker","component":"ChoicePicker","label":"Lane","variant":"multipleSelection","options":[{"label":"A","value":"a"}],"value":{"@path":"/lane"}}"#,
            ],
            dataModel: #"{"lane":["unknown"]}"#
        )
        assertValidationError(unknownOptionValue, expected: .invalidChoicePickerInitialValue(componentID: "picker"))
    }

    func testRejectsDisallowedTextVariantsAndNonWhitelistedComponents() {
        for variant in ["h1", "h2", "h3", "h4", "h5"] {
            let jsonl = makeSingleLineSurface(
                components: [
                    #"{"id":"root","component":"Column","children":["heading"]}"#,
                    #"{"id":"heading","component":"Text","text":"Title","variant":"\#(variant)"}"#,
                ],
                dataModel: "{}"
            )
            assertValidationError(jsonl, expected: .disallowedTextVariant(variant))
        }

        for disallowed in ["TextField", "Button", "Image", "CheckBox", "CustomWidget"] {
            let jsonl = makeSingleLineSurface(
                components: [
                    #"{"id":"root","component":"Column","children":["bad"]}"#,
                    #"{"id":"bad","component":"\#(disallowed)"}"#,
                ],
                dataModel: "{}"
            )
            assertValidationError(jsonl, expected: .disallowedComponent(disallowed))
        }
    }

    func testRejectsDuplicatePathsAndEmptyOrDuplicateFieldLabels() {
        let duplicatePath = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["first","second"]}"#,
                #"{"id":"first","component":"Slider","label":"First","min":0,"max":10,"value":{"@path":"/shared"}}"#,
                #"{"id":"second","component":"Slider","label":"Second","min":0,"max":10,"value":{"@path":"/shared"}}"#,
            ],
            dataModel: #"{"shared":5}"#
        )
        assertValidationError(duplicatePath, expected: .duplicateBindingPath("/shared"))

        let emptyLabel = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["first"]}"#,
                #"{"id":"first","component":"Slider","label":"   ","min":0,"max":10,"value":{"@path":"/first"}}"#,
            ],
            dataModel: #"{"first":5}"#
        )
        assertValidationError(emptyLabel, expected: .emptyOrDuplicateFieldLabel(componentID: "first"))

        let duplicateLabel = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["first","second"]}"#,
                #"{"id":"first","component":"Slider","label":"Priority","min":0,"max":10,"value":{"@path":"/first"}}"#,
                #"{"id":"second","component":"Slider","label":"priority","min":0,"max":10,"value":{"@path":"/second"}}"#,
            ],
            dataModel: #"{"first":2,"second":4}"#
        )
        assertValidationError(duplicateLabel, expected: .emptyOrDuplicateFieldLabel(componentID: "second"))
    }

    func testRejectsFunctionsActionsSendDataModelAndDynamicTemplates() {
        let sendDataModel = """
        {"version":"1.0","createSurface":{"surfaceId":"s1","catalogId":"\(basicCatalogURI)","sendDataModel":true,"components":[{"id":"root","component":"Column","children":["txt"]},{"id":"txt","component":"Text","text":"Hi","variant":"body"}],"dataModel":{}}}
        """
        assertValidationError(sendDataModel, expected: .sendDataModelNotAllowed)

        let functionCall = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["txt"]}"#,
                #"{"id":"txt","component":"Text","text":{"@call":"@index","args":{}},"variant":"body"}"#,
            ],
            dataModel: "{}"
        )
        assertValidationError(functionCall, expected: .functionCallNotAllowed)

        let checksProp = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["retries"]}"#,
                #"{"id":"retries","component":"Slider","label":"Retries","min":0,"max":5,"value":{"@path":"/retries"},"@checks":[{"condition":true,"message":"nope"}]}"#,
            ],
            dataModel: #"{"retries":2}"#
        )
        assertValidationError(checksProp, expected: .actionOrChecksNotAllowed)

        let dynamicTemplate = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":{"componentId":"rowItem","path":"/items"}}"#,
                #"{"id":"rowItem","component":"Text","text":"Item","variant":"body"}"#,
            ],
            dataModel: #"{"items":["a"]}"#
        )
        assertValidationError(dynamicTemplate, expected: .dynamicChildTemplateNotAllowed)
    }

    func testRejectsDanglingReferencesOrphansCyclesAndCorruptedLastLine() {
        let dangling = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["missingNode"]}"#,
            ],
            dataModel: "{}"
        )
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: dangling)) { error in
            guard let failure = error as? A2UIValidationFailure else {
                return XCTFail("Expected A2UIValidationFailure, got \(error)")
            }
            switch failure {
            case .cyclicOrUnresolvedNode, .sdkValidationFailed:
                break
            default:
                XCTFail("Unexpected failure for dangling reference: \(failure)")
            }
        }

        let orphan = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["visible"]}"#,
                #"{"id":"visible","component":"Text","text":"Visible","variant":"body"}"#,
                #"{"id":"orphanText","component":"Text","text":"Hidden","variant":"body"}"#,
            ],
            dataModel: "{}"
        )
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: orphan)) { error in
            guard let failure = error as? A2UIValidationFailure else {
                return XCTFail("Expected A2UIValidationFailure, got \(error)")
            }
            switch failure {
            case .unreferencedComponent("orphanText"), .sdkValidationFailed:
                break
            default:
                XCTFail("Unexpected failure for orphan component: \(failure)")
            }
        }

        let cycle = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["childA"]}"#,
                #"{"id":"childA","component":"Column","children":["root"]}"#,
            ],
            dataModel: "{}"
        )
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: cycle)) { error in
            guard let failure = error as? A2UIValidationFailure else {
                return XCTFail("Expected A2UIValidationFailure, got \(error)")
            }
            switch failure {
            case .cyclicOrUnresolvedNode, .sdkValidationFailed:
                break
            default:
                XCTFail("Unexpected failure for cycle: \(failure)")
            }
        }

        // 第一行完全合法，但末行损坏 -> 必须整体原子失败。
        let corruptedLastLine = A2UIP0Prompt.writableExampleJSONL + "\n{\"version\":\"1.0\",\"updateDataModel\":"
        assertValidationError(corruptedLastLine, expected: .malformedJSON(lineNumber: 2))
    }

    func testEnforcesSizeLineComponentDepthInputAndVisibleTextBudgets() {
        assertValidationError("", expected: .emptyPayload)

        let oversizedPayload = Data(repeating: 0x20, count: A2UIFormLimits.maxPayloadBytes + 1)
        XCTAssertThrowsError(try A2UIFormValidator.validate(data: oversizedPayload)) { error in
            XCTAssertEqual(
                error as? A2UIValidationFailure,
                .payloadTooLarge(
                    actualBytes: A2UIFormLimits.maxPayloadBytes + 1,
                    limitBytes: A2UIFormLimits.maxPayloadBytes
                )
            )
        }

        let oversizedLine = "{\"version\":\"1.0\",\"pad\":\"\(String(repeating: "a", count: A2UIFormLimits.maxLineBytes))\"}"
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: oversizedLine)) { error in
            guard case .lineTooLarge(let line, _, _) = error as? A2UIValidationFailure else {
                return XCTFail("Expected lineTooLarge, got \(error)")
            }
            XCTAssertEqual(line, 1)
        }

        // > 32 non-empty lines
        let headerLine = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["txt"]}"#,
                #"{"id":"txt","component":"Text","text":"Hi","variant":"body"}"#,
            ],
            dataModel: #"{"n":0}"#
        )
        let extraUpdates = (1...32).map { idx in
            #"{"version":"1.0","updateDataModel":{"surfaceId":"testSurface","path":"/n","value":\#(idx)}}"#
        }
        let tooManyLines = ([headerLine] + extraUpdates).joined(separator: "\n")
        assertValidationError(
            tooManyLines,
            expected: .invalidLineCount(actual: 33, min: 1, max: 32)
        )

        // > 64 components
        let childIDs = (1...64).map { "\"t\($0)\"" }.joined(separator: ",")
        var manyComponents = [#"{"id":"root","component":"Column","children":[\#(childIDs)]}"#]
        for idx in 1...64 {
            manyComponents.append(#"{"id":"t\#(idx)","component":"Text","text":"x","variant":"caption"}"#)
        }
        assertValidationError(
            makeSingleLineSurface(components: manyComponents, dataModel: "{}"),
            expected: .componentLimitExceeded(actual: 65, limit: 64)
        )

        // > 8 nesting depth (9 levels: root -> c2 -> ... -> c8 -> leaf)
        var deepComponents = [#"{"id":"root","component":"Column","children":["c2"]}"#]
        for level in 2...8 {
            let next = level == 8 ? "leaf" : "c\(level + 1)"
            deepComponents.append(#"{"id":"c\#(level)","component":"Column","children":["\#(next)"]}"#)
        }
        deepComponents.append(#"{"id":"leaf","component":"Text","text":"deep","variant":"body"}"#)
        assertValidationError(
            makeSingleLineSurface(components: deepComponents, dataModel: "{}"),
            expected: .nestingDepthExceeded(actual: 9, limit: 8)
        )

        // > 12 editable inputs (13 sliders)
        let sliderIDs = (1...13).map { "\"s\($0)\"" }.joined(separator: ",")
        var inputComponents = [#"{"id":"root","component":"Column","children":[\#(sliderIDs)]}"#]
        var dataPairs: [String] = []
        for idx in 1...13 {
            inputComponents.append(
                #"{"id":"s\#(idx)","component":"Slider","label":"Slider \#(idx)","min":0,"max":10,"value":{"@path":"/s\#(idx)"}}"#
            )
            dataPairs.append(#""s\#(idx)":5"#)
        }
        assertValidationError(
            makeSingleLineSurface(components: inputComponents, dataModel: "{\(dataPairs.joined(separator: ","))}") ,
            expected: .editableInputLimitExceeded(actual: 13, limit: 12)
        )

        // > 16 KiB visible text budget
        let hugeText = String(repeating: "A", count: A2UIFormLimits.maxVisibleTextBytes + 1)
        let textBudgetPayload = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["huge"]}"#,
                #"{"id":"huge","component":"Text","text":"\#(hugeText)","variant":"body"}"#,
            ],
            dataModel: "{}"
        )
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: textBudgetPayload)) { error in
            guard case .visibleTextBudgetExceeded(let actual, let limit) = error as? A2UIValidationFailure else {
                return XCTFail("Expected visibleTextBudgetExceeded, got \(error)")
            }
            XCTAssertGreaterThan(actual, limit)
            XCTAssertEqual(limit, A2UIFormLimits.maxVisibleTextBytes)
        }
    }

    func testHiddenDataModelKeysAreNeverExportedInSummaries() throws {
        let jsonl = makeSingleLineSurface(
            components: [
                #"{"id":"root","component":"Column","children":["modePicker"]}"#,
                #"{"id":"modePicker","component":"ChoicePicker","label":"Mode","variant":"mutuallyExclusive","options":[{"label":"Safe","value":"safe"},{"label":"Fast","value":"fast"}],"value":{"@path":"/visible/mode"}}"#,
            ],
            dataModel: #"{"visible":{"mode":["safe"]},"hiddenSecret":{"token":"SUPER_SECRET_TOKEN","internalFlag":true}}"#
        )

        let store = A2UIFormSessionStore()
        let scope = A2UICardScope(
            hostScope: HostScope(profileID: "host-a", installationID: "inst-a", generation: 1),
            sessionID: "s1",
            messageID: "m1",
            blockOrdinal: 0
        )
        store.load(jsonl: jsonl, for: scope)
        let runtime = try XCTUnwrap(store.runtime(for: scope))
        let summaries = try XCTUnwrap(runtime.buildSummaries(emptySelectionLabel: "None selected"))

        XCTAssertEqual(summaries.text, "Mode: Safe")
        XCTAssertTrue(summaries.json.contains("\"modePicker\": \"safe\""))
        XCTAssertFalse(summaries.text.contains("SUPER_SECRET_TOKEN"))
        XCTAssertFalse(summaries.json.contains("SUPER_SECRET_TOKEN"))
        XCTAssertFalse(summaries.json.contains("hiddenSecret"))
        XCTAssertFalse(summaries.json.contains("internalFlag"))
    }
}

private extension A2UIFormValidatorTests {
    func makeSingleLineSurface(
        surfaceID: String = "testSurface",
        components: [String],
        dataModel: String
    ) -> String {
        """
        {"version":"1.0","createSurface":{"surfaceId":"\(surfaceID)","catalogId":"\(basicCatalogURI)","components":[\(components.joined(separator: ","))],"dataModel":\(dataModel)}}
        """
    }

    func assertValidationError(
        _ jsonl: String,
        expected: A2UIValidationFailure,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try A2UIFormValidator.validate(jsonl: jsonl), file: file, line: line) { error in
            XCTAssertEqual(error as? A2UIValidationFailure, expected, file: file, line: line)
        }
    }
}
