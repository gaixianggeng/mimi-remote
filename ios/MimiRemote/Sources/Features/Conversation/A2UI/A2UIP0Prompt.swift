import BasicCatalog
import Foundation

/// P0 阶段最小双语可见能力提示与可直接通过严格校验的自包含可写 `.a2ui.jsonl` 示例。
///
/// 本阶段保持隔离（暂不接入生产 Composer），供 P0.2 单测与后续 Wave 2 多 Agent 提示词验证使用。
enum A2UIP0Prompt {
    /// 单行自包含 A2UI 1.0 可写表单示例：合法 camelCase ID、`body`/`caption`、
    /// `dataModel` + `@path` 绑定、仅 6 个 P0 白名单控件且禁用 `sendDataModel`。
    static let writableExampleJSONL: String = """
    {"version":"1.0","createSurface":{"surfaceId":"planOptions","catalogId":"\(V10BasicCatalog.catalogURI)","components":[{"id":"root","component":"Column","children":["titleText","hintText","dividerMain","frameworkPicker","featuresPicker","timeoutSlider"]},{"id":"titleText","component":"Text","text":"Confirm rollout plan","variant":"body"},{"id":"hintText","component":"Text","text":"Adjust choices below before adding to your reply draft.","variant":"caption"},{"id":"dividerMain","component":"Divider","axis":"horizontal"},{"id":"frameworkPicker","component":"ChoicePicker","label":"Target runtime","variant":"mutuallyExclusive","displayStyle":"chips","options":[{"label":"iOS Simulator","value":"simulator"},{"label":"Physical iPad","value":"device"},{"label":"Mac Catalyst","value":"catalyst"}],"value":{"@path":"/plan/target"}},{"id":"featuresPicker","component":"ChoicePicker","label":"Verification checks","variant":"multipleSelection","displayStyle":"checkbox","options":[{"label":"Unit tests","value":"unit"},{"label":"UI smoke","value":"ui"},{"label":"Dark appearance","value":"dark"}],"value":{"@path":"/plan/checks"}},{"id":"timeoutSlider","component":"Slider","label":"Build timeout","min":10,"max":120,"steps":11,"value":{"@path":"/plan/timeoutSeconds"},"@metadata":{"extensions":{"unit":"s"}}}],"dataModel":{"plan":{"target":["simulator"],"checks":["unit","ui"],"timeoutSeconds":60}}}}
    """

    static func instructions(for language: AppLanguage = AppLanguage.stored()) -> String {
        L10n.text("ui.a2ui_p0_prompt_instructions", language: language)
    }

    static func requestSlot(for language: AppLanguage = AppLanguage.stored()) -> String {
        L10n.text("ui.a2ui_p0_prompt_request_slot", language: language)
    }

    static func visiblePrompt(for language: AppLanguage = AppLanguage.stored()) -> String {
        "\(instructions(for: language))\n\n```jsonl\n\(writableExampleJSONL)\n```\n\n\(requestSlot(for: language))"
    }
}
