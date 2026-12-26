import BasicCatalog
import Foundation

/// File contents shared by the visible composer example, fixtures and tests.
/// The decoder and renderer never inspect these IDs, paths or surface names.
enum A2UIVisualExamples {
    private typealias Object = [String: Any]

    static var prompt: String {
        "\(L10n.text("ui.a2ui_scene_prompt"))\n\n```jsonl\n\(focus)\n```"
    }

    static var focus: String {
        let landscape: [Object] = [
            ["circle": [148, 547, 129], "fill": "#F19A56"],
            ["curve": [811, 223, 824, 220, 836, 244, 844, 218, 858, 211], "width": 6, "stroke": "#26453C"],
            ["curve": [780, 281, 791, 279, 798, 298, 805, 275, 816, 273], "width": 5, "stroke": "#26453C"],
            ["polygon": [0, 566, 58, 593, 112, 579, 181, 643, 239, 607, 335, 669, 470, 761,
                         538, 739, 631, 644, 689, 649, 748, 590, 779, 531, 820, 548, 895, 462,
                         930, 482, 971, 446, 1000, 386, 1000, 1000, 0, 1000], "fill": "#D4AE91"],
            ["polygon": [0, 598, 75, 653, 124, 677, 158, 712, 261, 743, 339, 788, 480, 817,
                         560, 823, 656, 765, 715, 759, 790, 692, 814, 698, 903, 620, 919, 581,
                         957, 595, 1000, 547, 1000, 1000, 0, 1000], "fill": "#94A69A"],
            ["polygon": [0, 646, 34, 682, 72, 676, 119, 717, 151, 713, 202, 757, 249, 761, 306, 797,
                         361, 801, 427, 843, 541, 869, 711, 831, 784, 776, 841, 794, 880, 747,
                         942, 710, 1000, 681, 1000, 1000, 0, 1000], "fill": "#50786D"],
            ["polygon": [0, 791, 71, 777, 128, 796, 171, 839, 281, 862, 393, 924, 466, 939,
                         619, 899, 660, 881, 697, 893, 751, 855, 795, 864, 859, 830,
                         898, 846, 969, 788, 1000, 766, 1000, 1000, 0, 1000], "fill": "#204A43"]
        ]
        var layers = landscape
        for (x, y, h) in [(71, 784, 106), (108, 797, 74), (907, 842, 122), (944, 813, 136)] {
            let w = h / 6
            let pine = [x - w, y, x - w / 2, y - h / 3, x - w, y - h / 3, x, y - h,
                        x + w, y - h / 3, x + w / 2, y - h / 3, x + w, y]
            layers.append(["polygon": pine, "fill": "#204A43"])
        }
        let nodes: [Object] = [
            ["id": "root", "component": "Column", "children": ["sky", "plan", "options", "clock"]],
            visual("sky", "Illustration", [
                "label": L10n.text("ui.a2ui_scenery"), "gradient": ["#F1D9BC", "#FFEDCB", "#FFF5DC"],
                "layers": layers, "child": "dial"
            ]),
            visual("dial", "ProgressRing", [
                "label": L10n.text("ui.debug_html_focus"), "source": "clock", "tint": "#23534A"
            ]),
            ["id": "plan", "component": "ChoicePicker", "displayStyle": "chips",
             "variant": "mutuallyExclusive",
             "label": L10n.text("ui.a2ui_example_plan"),
             "options": [["value": "a", "label": L10n.text("ui.a2ui_example_a")],
                         ["value": "b", "label": L10n.text("ui.a2ui_example_b")]],
             "value": ["@path": "/plan"]],
            visual("options", "Conditional", ["source": "plan", "equals": "b", "child": "quick", "otherwise": "hint"]),
            ["id": "hint", "component": "Text", "variant": "caption", "text": L10n.text("ui.debug_html_hint_a")],
            visual("quick", "Presets", ["target": "clock", "values": [15, 25]]),
            visual("clock", "Countdown", [
                "unit": "minutes", "label": L10n.text("ui.a2ui_length"), "value": ["@path": "/minutes"]
            ])
        ]
        return document("focus", nodes, data: ["minutes": 25, "plan": ["a"]])
    }

    static var progress: String {
        let chart: [Object] = [
            ["circle": [817, 362, 212], "fill": "#F1F1FF"],
            ["polygon": [0, 517, 157, 340, 374, 773, 675, 732, 842, 561, 1000, 150,
                         1000, 1000, 0, 1000], "fill": "#A5B5EC"],
            ["polygon": [0, 660, 153, 734, 282, 600, 440, 805, 638, 874, 834, 613,
                         1000, 521, 1000, 1000, 0, 1000], "fill": "#617CC1"],
            ["curve": [0, 701, 146, 550, 269, 734, 335, 835, 471, 860, 732, 937,
                       816, 551, 888, 290, 1000, 527], "stroke": "#F5F6FC", "width": 8]
        ]
        return document("review", [
            ["id": "root", "component": "Column", "children": ["chart", "checks", "targets"]],
            visual("chart", "Illustration", [
                "label": L10n.text("ui.a2ui_graph"), "gradient": ["#DBE9FF", "#EAE0F7"],
                "layers": chart, "child": "indicator", "aspect": 2.6
            ]),
            visual("indicator", "ProgressRing", [
                "label": L10n.text("ui.a2ui_coverage"), "source": "checks", "tint": "#385BBA"
            ]),
            ["id": "checks", "component": "Slider", "label": L10n.text("ui.a2ui_checked"),
             "min": 0, "max": 40, "steps": 40, "value": ["@path": "/checked"]],
            visual("targets", "Presets", ["target": "checks", "values": [10, 20, 30, 40]])
        ], data: ["checked": 28])
    }

    #if DEBUG
    /// 同一 surface 和字段 ID 可在不同卡片里独立选择和配色。
    static func accentSample(tint: String?, checklistTint: String?) -> String {
        func ring(_ id: String, source: String, tint: String?) -> Object {
            var props: Object = ["label": source, "source": source]
            if let tint { props["tint"] = tint }
            return visual(id, "ProgressRing", props)
        }
        return document("colors", [
            ["id": "root", "component": "Column", "children": ["dial", "progress", "items", "tasks"]],
            ring("dial", source: "progress", tint: tint),
            ["id": "progress", "component": "ChoicePicker", "label": "Progress", "variant": "mutuallyExclusive",
             "displayStyle": "chips", "value": ["@path": "/percent"],
             "options": ["25%", "50%", "75%", "100%"].map { ["label": $0, "value": $0] }],
            ring("items", source: "tasks", tint: checklistTint),
            ["id": "tasks", "component": "ChoicePicker", "label": "Checklist", "variant": "multipleSelection",
             "displayStyle": "checkbox", "value": ["@path": "/tasks"],
             "options": [["label": "Design", "value": "design"], ["label": "Review", "value": "review"]]],
        ], data: ["percent": ["25%"], "tasks": ["design"]])
    }
    #endif

    private static func visual(_ id: String, _ name: String, _ properties: Object) -> Object {
        properties.merging(["id": id, "component": name, "@catalogId": A2UIVisualSchema.catalogID]) { _, new in new }
    }

    private static func document(_ id: String, _ components: [Object], data: Object = [:]) -> String {
        let surface: Object = [
            "surfaceId": id, "catalogId": V10BasicCatalog.catalogURI, "components": components, "dataModel": data
        ]
        let message: Object = ["version": "1.0", "createSurface": surface]
        guard let bytes = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes, .sortedKeys])
        else { return "" }
        return String(decoding: bytes, as: UTF8.self)
    }
}
