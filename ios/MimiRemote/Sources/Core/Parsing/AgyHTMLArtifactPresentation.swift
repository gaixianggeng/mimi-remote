import Foundation

struct HTMLArtifactPresentation {
    let blocks: [MarkdownBlock]
    let paths: Set<String>
    private(set) var insertions: [Int: [HTMLArtifact]] = [:]

    init(
        blocks: [MarkdownBlock], references: [ConversationFileReference],
        codexItem: HTMLArtifact.Item? = nil, workspace: String? = nil, acceptsEmbeds: Bool = true
    ) {
        let htmlPaths = Set(references.lazy.map(\.path).filter {
            URL(fileURLWithPath: $0).pathExtension.lowercased() == "html"
        })
        guard !htmlPaths.isEmpty || codexItem != nil || workspace != nil else {
            self.blocks = blocks
            self.paths = []
            return
        }

        var paths = Set<String>()
        var visibleBlocks = [MarkdownBlock]()
        var count = 0
        for block in blocks {
            guard let html = block.rawHTML else {
                visibleBlocks.append(block)
                if count < 12, workspace != nil || !htmlPaths.isEmpty {
                    for destination in Self.destinations(in: block) where count < 12 {
                        guard let file = Self.localHTML(destination, workspace: workspace),
                              paths.insert(file.path).inserted else { continue }
                        insertions[visibleBlocks.count, default: []].append(.file(file, embedded: false))
                        count += 1
                    }
                }
                continue
            }

            // CommonMark joins adjacent HTML lines in one block. Only consume the leading
            // embed lines so tags inside an ordinary HTML example retain their literal text.
            let lines = html.split(separator: "\n", omittingEmptySubsequences: false)
            var visible: [Substring] = []
            var consumed = 0
            var replaced = false
            for line in lines {
                if let codexItem, let blockID = Self.visualizationID(in: String(line)) {
                    if count < 12 {
                        insertions[visibleBlocks.count, default: []].append(.visualization(codexItem, blockID: blockID))
                        count += 1
                    } else {
                        visible.append(Substring(L10n.text("ui.html_codex_title")))
                        replaced = true
                    }
                    consumed += 1
                    continue
                }
                guard acceptsEmbeds, let path = Self.embedPath(in: String(line)) else { break }
                consumed += 1
                if count < 12, htmlPaths.contains(path),
                   let file = references.first(where: { $0.path == path }) {
                    paths.insert(path)
                    insertions[visibleBlocks.count, default: []].append(.file(file, embedded: true))
                    count += 1
                } else {
                    visible.append(line)
                }
            }
            guard replaced || visible.count < consumed else {
                visibleBlocks.append(block)
                continue
            }
            visible.append(contentsOf: lines.dropFirst(consumed))
            let remainder = visible.joined(separator: "\n")
            guard !remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let inline = MarkdownInlineText(attributed: AttributedString(remainder), plain: remainder, hasFormatting: false)
            visibleBlocks.append(MarkdownBlock(id: block.id, sourceByteRange: block.sourceByteRange,
                                               kind: .paragraph(inline), rawHTML: remainder))
        }
        self.blocks = visibleBlocks
        self.paths = paths
    }

    // Preserve inline code, quoted examples and fenced samples as literals. For an actual
    // Markdown link inside a list the card follows the list, preserving the list numbering.
    private static func destinations(in block: MarkdownBlock) -> [String] {
        switch block.kind {
        case .paragraph(let text), .heading(_, let text):
            return text.htmlDestinations
        case .bulletList(let items, _), .orderedList(_, let items, _):
            return items.flatMap { $0.blocks.flatMap(destinations) }
        case .taskList(let items):
            return items.flatMap { $0.blocks.flatMap(destinations) }
        default:
            return []
        }
    }

    static func readableText(_ text: String) -> String {
        guard text.contains("<mimi-visualization") || text.contains("<agent-embed") else { return text }
        return text.components(separatedBy: .newlines).map { line in
            if visualizationID(in: line) != nil { return L10n.text("ui.html_codex_title") }
            if let path = embedPath(in: line) { return HTMLArtifact.cleanLabel(URL(fileURLWithPath: path).lastPathComponent) }
            return line
        }.joined(separator: "\n")
    }

    static func localHTML(_ destination: String, workspace: String?) -> ConversationFileReference? {
        guard let components = URLComponents(string: destination),
              components.scheme == nil || components.scheme == "file", components.host?.isEmpty != false,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              !destination.hasPrefix("//") else { return nil }
        let path = components.path
        guard path.lowercased().hasSuffix(".html"), !path.contains("\\"),
              !path.contains(where: { $0.isNewline }), !path.contains("\0"),
              !path.split(separator: "/").contains("..") else { return nil }
        let absolute: String
        if path.hasPrefix("/") {
            absolute = path
        } else {
            guard components.scheme == nil, !path.hasPrefix("~"), let workspace, workspace.hasPrefix("/") else { return nil }
            absolute = URL(fileURLWithPath: workspace, isDirectory: true).appendingPathComponent(path).standardizedFileURL.path
        }
        return ConversationFileReference(path: absolute, name: URL(fileURLWithPath: absolute).lastPathComponent)
    }

    static func visualizationID(in html: String) -> String? {
        let prefix = #"<mimi-visualization id=""#
        let suffix = #""></mimi-visualization>"#
        let tag = html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tag.hasPrefix(prefix), tag.hasSuffix(suffix) else { return nil }
        let id = tag.dropFirst(prefix.count).dropLast(suffix.count)
        guard id.count == 32, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return String(id)
    }

    private static let embedPattern = try! NSRegularExpression(
        pattern: #"\A\s*<agent-embed\s+src\s*=\s*(?:"(file:///[^"<>\r\n]+)"|'(file:///[^'<>\r\n]+)')\s*(?:/\s*>|>\s*</agent-embed\s*>)\s*\z"#,
        options: .caseInsensitive
    )

    static func embedPath(in html: String) -> String? {
        guard let match = embedPattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let source = Range(match.range(at: 1), in: html) ?? Range(match.range(at: 2), in: html),
              let url = URL(string: String(html[source])), url.isFileURL,
              url.pathExtension.lowercased() == "html",
              let reference = ConversationFileReferenceDetector.references(in: String(html[source]), limit: 1).first,
              url.path == reference.path else {
            return nil
        }
        return reference.path
    }
}
