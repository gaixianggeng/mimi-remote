import Foundation

/// The entire request is visible, editable composer text. There is no hidden
/// instruction, implicit file access, or extra message on the agent channel.
enum A2UIPrompt {
    static var text: String {
        L10n.text("ui.a2ui_prompt") + "\n" + example
    }

    static var example: String {
        let components: [[String: Any]] = [
            ["id": "root", "component": "Column", "children": ["plan", "duration"]],
            ["id": "plan", "component": "ChoicePicker", "label": L10n.text("ui.a2ui_example_plan"),
             "options": [["value": "a", "label": L10n.text("ui.a2ui_example_a")],
                         ["value": "b", "label": L10n.text("ui.a2ui_example_b")]],
             "value": ["a"]],
            ["id": "duration", "component": "Slider", "label": L10n.text("ui.a2ui_example_time"),
             "min": 5, "max": 60, "steps": 11, "value": 25]
        ]
        let surface: [String: Any] = ["surfaceId": "focus", "catalogId": A2UIDocument.catalog, "components": components]
        let message: [String: Any] = ["version": "1.0", "createSurface": surface]
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes, .sortedKeys])
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
