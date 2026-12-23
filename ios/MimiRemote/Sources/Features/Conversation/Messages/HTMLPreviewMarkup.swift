import Foundation

/// Best-effort diagnostics for self-contained pages, never an authorization decision.
/// The content rules, CSP and scheme handler still apply to every page.
struct HTMLPreviewMarkup {
    private static let attributes = #"(?:[^"'<>]++|"[^"]*+"|'[^']*+')*+"#
    // Consume comments and raw-text elements as units. Markup in script templates
    // and example text inside a textarea must not become independent resources.
    private static let tags = try! NSRegularExpression(pattern:
        #"(?is)<!--.*?(?:-->|\z)|<(script|style|title|textarea)(?=[\s/>])(\#(attributes))>(.*?)(?:</\1\s*>|\z)|<(!doctype|[a-z][\w:-]*)(\#(attributes))>"#)
    private static let attribute = try! NSRegularExpression(pattern:
        #"\s([\w:.-]++)\s*+=\s*+(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#)
    // Ignore comments and lexical strings. Retain just the opening delimiter so
    // imports can be recognized without looking inside a string or template.
    private static let jsLiterals = try! NSRegularExpression(pattern:
        #"(?s)//[^\r\n]*|/\*.*?(?:\*/|\z)|(")(?:[^"\\]++|\\.)*+"|(')(?:[^'\\]++|\\.)*+'|(\x60)(?:[^\x60\\]++|\\.)*+\x60"#)
    // 页面可以定义自己的同名方法；可选 Tweak 方法是否受支持只在运行时实际调用时判断。
    private static let jsDependency = try! NSRegularExpression(pattern:
        #"\bimport\s*\(\s*["'\x60]"#)
    private static let moduleDependency = try! NSRegularExpression(pattern:
        #"\b(?:import\s*|(?:import|export)\s+[^;'"`]{1,256}\s+from\s*)["']"#)
    private static let cssTokens = try! NSRegularExpression(pattern:
        #"(?is)/\*.*?(?:\*/|\z)|"(?:[^"\\]++|\\.)*+"|'(?:[^'\\]++|\\.)*+'|(@import\b)|\burl\(\s*["']?([^"'\s)]++)"#)

    let source: String
    let isFullPage: Bool
    let hasViewport: Bool
    let unsupported: Bool
    private let tailwind: [(script: NSRange, src: NSRange)]
    var usesTailwind: Bool { !tailwind.isEmpty }

    init(_ source: String) {
        self.source = source
        let input = source as NSString
        var fullPage = false, viewport = false, missing = false
        var scripts: [(NSRange, NSRange)] = []
        Self.tags.enumerateMatches(in: source, range: NSRange(location: 0, length: input.length)) { match, _, _ in
            guard let match, match.range(at: 0).length > 0 else { return }
            let raw = match.range(at: 1).location != NSNotFound
            let nameRange = match.range(at: raw ? 1 : 4)
            guard nameRange.location != NSNotFound else { return } // comment
            let name = input.substring(with: nameRange).lowercased()
            let attrs = match.range(at: raw ? 2 : 5)
            var type = ""
            var seen = Set<String>()
            for attr in Self.attribute.matches(in: source, range: attrs) {
                let key = input.substring(with: attr.range(at: 1)).lowercased()
                guard seen.insert(key).inserted,
                      let range = (2...4).map({ attr.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { continue }
                let value = input.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                switch (name, key) {
                case ("script", "src"):
                    if value == AgyHTMLPreviewSource.scriptURL.absoluteString {
                        scripts.append((match.range, range))
                    } else if !value.isEmpty {
                        missing = true
                    }
                case ("script", "type"):
                    type = value.lowercased()
                case ("img", "src"), ("audio", "src"), ("video", "src"), ("source", "src"), ("video", "poster"):
                    if !value.isEmpty && !value.lowercased().hasPrefix("data:") { missing = true }
                case ("link", "rel"):
                    if value.lowercased().split(whereSeparator: \.isWhitespace).contains("stylesheet") { missing = true }
                case ("meta", "name"):
                    if value.lowercased() == "viewport" { viewport = true }
                case (_, "style"), (_, "fill"), (_, "stroke"), (_, "filter"):
                    if Self.hasCSSDependency(value) { missing = true }
                default: break
                }
            }
            switch name {
            case "html", "!doctype": fullPage = true
            case "iframe", "viz-calendar": missing = true
            case "style" where raw:
                if Self.hasCSSDependency(input.substring(with: match.range(at: 3))) { missing = true }
            case "script" where raw && (type.isEmpty || type == "module" || type.contains("javascript") || type.contains("ecmascript")):
                if Self.hasJSDependency(input.substring(with: match.range(at: 3)), module: type == "module") { missing = true }
            default:
                if name.hasPrefix("dash-") { missing = true }
            }
        }
        isFullPage = fullPage
        hasViewport = viewport
        unsupported = missing
        tailwind = scripts
    }

    func content(tailwindURL: URL?) -> String {
        guard usesTailwind else { return source }
        let output = NSMutableString(string: source)
        for entry in tailwind.reversed() {
            if let tailwindURL {
                output.replaceCharacters(in: entry.src, with: tailwindURL.absoluteString)
            } else {
                output.deleteCharacters(in: entry.script)
            }
        }
        return output as String
    }

    private static func hasJSDependency(_ script: String, module: Bool) -> Bool {
        let code = jsLiterals.stringByReplacingMatches(in: script, range: NSRange(script.startIndex..., in: script),
                                                       withTemplate: "$1$2$3")
        let range = NSRange(code.startIndex..., in: code)
        return jsDependency.firstMatch(in: code, range: range) != nil
            || (module && moduleDependency.firstMatch(in: code, range: range) != nil)
    }

    private static func hasCSSDependency(_ css: String) -> Bool {
        let text = css as NSString
        for match in cssTokens.matches(in: css, range: NSRange(location: 0, length: text.length)) {
            if match.range(at: 1).location != NSNotFound { return true }
            let range = match.range(at: 2)
            guard range.location != NSNotFound else { continue }
            let url = text.substring(with: range).lowercased()
            if !url.hasPrefix("data:") && !url.hasPrefix("#") { return true }
        }
        return false
    }
}
