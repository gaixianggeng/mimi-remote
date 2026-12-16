import Foundation

struct AgyHTMLArtifactPresentation {
    let blocks: [MarkdownBlock]
    let paths: Set<String>

    init(blocks: [MarkdownBlock], references: [ConversationFileReference]) {
        let htmlPaths = Set(references.lazy.map(\.path).filter {
            URL(fileURLWithPath: $0).pathExtension.lowercased() == "html"
        })
        guard !htmlPaths.isEmpty else {
            self.blocks = blocks
            self.paths = []
            return
        }

        var paths = Set<String>()
        self.blocks = blocks.compactMap { block in
            guard let html = block.rawHTML else { return block }
            if let path = Self.embedPath(in: html), htmlPaths.contains(path) {
                paths.insert(path)
                return nil
            }

            // CommonMark joins adjacent HTML lines in one block. Only consume the leading
            // embed lines so tags inside an ordinary HTML example retain their literal text.
            let lines = html.split(separator: "\n", omittingEmptySubsequences: false)
            var visible: [Substring] = []
            var consumed = 0
            for line in lines {
                guard let path = Self.embedPath(in: String(line)) else { break }
                consumed += 1
                if htmlPaths.contains(path) {
                    paths.insert(path)
                } else {
                    visible.append(line)
                }
            }
            guard visible.count < consumed else { return block }
            visible.append(contentsOf: lines.dropFirst(consumed))
            let remainder = visible.joined(separator: "\n")
            guard !remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let inline = MarkdownInlineText(attributed: AttributedString(remainder), plain: remainder, hasFormatting: false)
            return MarkdownBlock(id: block.id, sourceByteRange: block.sourceByteRange,
                                 kind: .paragraph(inline), rawHTML: remainder)
        }
        self.paths = paths
    }

    private static let embedPattern = try! NSRegularExpression(
        pattern: #"\A\s*<agent-embed\s+src\s*=\s*(?:"(file:///[^"<>\r\n]+)"|'(file:///[^'<>\r\n]+)')\s*(?:/\s*>|>\s*</agent-embed\s*>)\s*\z"#,
        options: .caseInsensitive
    )

    private static func embedPath(in html: String) -> String? {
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
