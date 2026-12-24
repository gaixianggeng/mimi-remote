package httpapi

import (
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"unicode/utf8"
)

const (
	a2uiArtifactExtension = ".a2ui.jsonl"
	a2uiMaxPerItem        = 12
)

type a2uiArtifactRef struct {
	absPath string
	relPath string
}

// containsA2UISuffixFold 做零分配 ASCII 大小写不敏感预筛，避免对无关帧做 JSON 解码或正文扫描。
func containsA2UISuffixFold(data []byte) bool {
	const needle = a2uiArtifactExtension
	if len(data) < len(needle) {
		return false
	}
	limit := len(data) - len(needle)
	for i := 0; i <= limit; i++ {
		if data[i] != '.' {
			continue
		}
		matched := true
		for j := 1; j < len(needle); j++ {
			b := data[i+j]
			if b >= 'A' && b <= 'Z' {
				b += 'a' - 'A'
			}
			if b != needle[j] {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

// extractA2UIArtifactReferences 从助手最终正文中提取指向当前工作区内 .a2ui.jsonl 文件的引用。
// 严格排除围栏代码块、缩进代码块、引用块、行内代码、Codex 可视化指令与原始嵌入标签；
// 只接受 Markdown 链接（支持工作区相对路径、绝对路径与 file:/// URI）及正文里显式出现的
// 绝对 POSIX 路径 / file:/// URI，按出现顺序去重并限制单项最多 12 条。
func extractA2UIArtifactReferences(content, workspaceRoot, configuredRoot string) []a2uiArtifactRef {
	if workspaceRoot == "" || !filepath.IsAbs(workspaceRoot) || !containsA2UISuffixFold([]byte(content)) {
		return nil
	}
	workspaceRoot = filepath.Clean(workspaceRoot)
	if configuredRoot != "" {
		if filepath.IsAbs(configuredRoot) {
			configuredRoot = filepath.Clean(configuredRoot)
		} else {
			configuredRoot = ""
		}
	}

	paragraphs := extractA2UIProseParagraphs(content)
	if len(paragraphs) == 0 {
		return nil
	}

	var refs []a2uiArtifactRef
	seen := make(map[string]struct{})
	addCandidate := func(raw string, allowRelative bool) {
		if len(refs) >= a2uiMaxPerItem {
			return
		}
		ref, ok := normalizeA2UIReference(raw, workspaceRoot, configuredRoot, allowRelative)
		if !ok {
			return
		}
		if _, dup := seen[ref.relPath]; dup {
			return
		}
		seen[ref.relPath] = struct{}{}
		refs = append(refs, ref)
	}

	for _, paragraph := range paragraphs {
		if len(refs) >= a2uiMaxPerItem {
			break
		}
		stripped := stripInlineCodeSpans(paragraph)
		if !containsA2UISuffixFold([]byte(stripped)) {
			continue
		}
		scanA2UIProseSegment(stripped, addCandidate)
	}
	return refs
}

// 标题和分隔线不接受段落续行。列表要打断段落，首项须非空，有序列表还须从 1 开始。
var (
	a2uiHeadingOrRule = regexp.MustCompile(`^ {0,3}(?:#{1,6}(?:[ \t]|$)|(?:-[ \t]*){3,}$|(?:\*[ \t]*){3,}$|(?:_[ \t]*){3,}$)`)
	a2uiListStart     = regexp.MustCompile(`^ {0,3}(?:[-+*]|0{0,8}1[.)])[ \t]+[^ \t]`)
)

// extractA2UIProseParagraphs 过滤围栏代码块、缩进代码块、引用块和原生嵌入行，按段落聚合普通正文。
func extractA2UIProseParagraphs(content string) []string {
	normalized := strings.ReplaceAll(content, "\r\n", "\n")
	normalized = strings.ReplaceAll(normalized, "\r", "\n")
	lines := strings.Split(normalized, "\n")

	var paragraphs []string
	var current []string
	flush := func() {
		if len(current) > 0 {
			paragraphs = append(paragraphs, strings.Join(current, "\n"))
			current = current[:0]
		}
	}

	var fenceChar byte
	fenceLen := 0
	inQuoteParagraph := false
	for _, line := range lines {
		if fenceLen > 0 {
			if isClosingMarkdownFence(line, fenceChar, fenceLen) {
				fenceChar = 0
				fenceLen = 0
			}
			continue
		}
		// Markdown 空行只允许空格和制表符；不换行空格仍是正文。
		markdown := strings.Trim(line, " \t")
		if markdown == "" {
			flush()
			inQuoteParagraph = false
			continue
		}
		if strings.HasPrefix(line, "    ") || strings.HasPrefix(line, "\t") {
			flush()
			continue
		}
		if char, length, ok := openingMarkdownFence(line); ok {
			flush()
			inQuoteParagraph = false
			fenceChar = char
			fenceLen = length
			continue
		}
		trimmed := strings.TrimSpace(markdown)
		if strings.HasPrefix(trimmed, ">") {
			flush()
			body := strings.TrimPrefix(strings.TrimPrefix(markdown, ">"), " ")
			// 引用中的围栏行（包括结束围栏）不会开启允许省略 > 的段落。
			_, _, fence := openingMarkdownFence(body)
			inQuoteParagraph = body != "" && !fence && !a2uiHeadingOrRule.MatchString(body)
			continue
		}
		// 引用段落允许省略后续行的 >。直到空行或新的块开始，整段都不能签发工件。
		if inQuoteParagraph {
			if !a2uiHeadingOrRule.MatchString(line) && !a2uiListStart.MatchString(line) {
				continue
			}
			inQuoteParagraph = false
		}
		if strings.HasPrefix(trimmed, "<mimi-visualization ") ||
			strings.HasPrefix(strings.ToLower(trimmed), "<agent-embed") {
			flush()
			continue
		}
		cleanedLine := withoutVisualizationReferences(line)
		if strings.TrimSpace(cleanedLine) == "" {
			flush()
			continue
		}
		current = append(current, cleanedLine)
	}
	flush()
	return paragraphs
}

func leadingSpaceCount(line string) int {
	n := 0
	for n < len(line) && line[n] == ' ' {
		n++
	}
	return n
}

func openingMarkdownFence(line string) (byte, int, bool) {
	spaces := leadingSpaceCount(line)
	if spaces > 3 || spaces >= len(line) {
		return 0, 0, false
	}
	rest := line[spaces:]
	ch := rest[0]
	if ch != '`' && ch != '~' {
		return 0, 0, false
	}
	n := 0
	for n < len(rest) && rest[n] == ch {
		n++
	}
	if n < 3 {
		return 0, 0, false
	}
	// CommonMark 约定反引号围栏的 info string 不能包含反引号；这样单行 ```code``` 仍被当作行内代码。
	if ch == '`' && strings.IndexByte(rest[n:], '`') >= 0 {
		return 0, 0, false
	}
	return ch, n, true
}

func isClosingMarkdownFence(line string, fenceChar byte, fenceLen int) bool {
	spaces := leadingSpaceCount(line)
	if spaces > 3 || spaces >= len(line) {
		return false
	}
	rest := line[spaces:]
	if rest[0] != fenceChar {
		return false
	}
	n := 0
	for n < len(rest) && rest[n] == fenceChar {
		n++
	}
	return n >= fenceLen && strings.TrimSpace(rest[n:]) == ""
}

// stripInlineCodeSpans 按 CommonMark 规则剥离同长反引号包裹的行内代码，用空格占位避免左右词拼接。
func stripInlineCodeSpans(text string) string {
	if strings.IndexByte(text, '`') < 0 {
		return text
	}
	var b strings.Builder
	b.Grow(len(text))
	for i := 0; i < len(text); {
		if text[i] != '`' {
			b.WriteByte(text[i])
			i++
			continue
		}
		runEnd := i
		for runEnd < len(text) && text[runEnd] == '`' {
			runEnd++
		}
		runLen := runEnd - i
		closeStart := findMatchingBacktickRun(text, runEnd, runLen)
		if closeStart < 0 {
			b.WriteString(text[i:runEnd])
			i = runEnd
			continue
		}
		b.WriteByte(' ')
		i = closeStart + runLen
	}
	return b.String()
}

func findMatchingBacktickRun(text string, start int, runLen int) int {
	for i := start; i < len(text); {
		if text[i] != '`' {
			i++
			continue
		}
		end := i
		for end < len(text) && text[end] == '`' {
			end++
		}
		if end-i == runLen {
			return i
		}
		i = end
	}
	return -1
}

// scanA2UIProseSegment 从已剥离代码块和行内代码的段落中，按从左到右顺序提取 Markdown 链接和裸绝对路径。
func scanA2UIProseSegment(segment string, add func(raw string, allowRelative bool)) {
	for i := 0; i < len(segment); {
		if segment[i] == '!' && i+1 < len(segment) && segment[i+1] == '[' && !isBackslashEscaped(segment, i) {
			if _, nextIdx, ok := parseMarkdownLinkDestination(segment, i+1); ok {
				// 跳过整段 Markdown 图片语法 ![alt](dest)，避免括号里的绝对路径被裸路径扫描器误提。
				i = nextIdx
				continue
			}
		}
		if segment[i] == '[' && !isEscapedOrImageStart(segment, i) {
			if dest, nextIdx, ok := parseMarkdownLinkDestination(segment, i); ok {
				add(dest, true)
				i = nextIdx
				continue
			}
		}
		if isBareA2UIPathStart(segment, i) {
			if raw, nextIdx, ok := scanBareA2UIPath(segment, i); ok {
				add(raw, false)
				i = nextIdx
				continue
			}
		}
		_, width := utf8.DecodeRuneInString(segment[i:])
		if width <= 0 {
			width = 1
		}
		i += width
	}
}

func isBackslashEscaped(text string, index int) bool {
	backslashes := 0
	for j := index - 1; j >= 0 && text[j] == '\\'; j-- {
		backslashes++
	}
	return backslashes%2 == 1
}

func isEscapedOrImageStart(text string, index int) bool {
	if index == 0 {
		return false
	}
	if text[index-1] == '!' && !isBackslashEscaped(text, index-1) {
		return true
	}
	return isBackslashEscaped(text, index)
}

// parseMarkdownLinkDestination 解析位于 index 处的 [label](dest [title])，返回原始目标与右括号后的下标。
func parseMarkdownLinkDestination(text string, index int) (string, int, bool) {
	depth := 0
	closeBracket := -1
	for j := index; j < len(text); j++ {
		if text[j] == '\\' && j+1 < len(text) {
			j++
			continue
		}
		switch text[j] {
		case '[':
			depth++
		case ']':
			depth--
			if depth == 0 {
				closeBracket = j
			}
		}
		if closeBracket >= 0 {
			break
		}
	}
	if closeBracket < 0 || closeBracket+1 >= len(text) || text[closeBracket+1] != '(' {
		return "", 0, false
	}
	p := closeBracket + 2
	for p < len(text) && (text[p] == ' ' || text[p] == '\t') {
		p++
	}
	if p >= len(text) || text[p] == ')' {
		return "", 0, false
	}

	var dest string
	if text[p] == '<' {
		endAngle := strings.IndexAny(text[p+1:], ">\r\n")
		if endAngle < 0 || text[p+1+endAngle] != '>' {
			return "", 0, false
		}
		dest = text[p+1 : p+1+endAngle]
		p = p + 2 + endAngle
	} else {
		start := p
		parenDepth := 0
		for p < len(text) {
			ch := text[p]
			if ch == '\\' && p+1 < len(text) {
				p += 2
				continue
			}
			if ch == '\n' || ch == '\r' || ch == '\t' || ch == ' ' {
				break
			}
			if ch == '(' {
				parenDepth++
			} else if ch == ')' {
				if parenDepth == 0 {
					break
				}
				parenDepth--
			}
			p++
		}
		dest = text[start:p]
	}

	for p < len(text) && (text[p] == ' ' || text[p] == '\t') {
		p++
	}
	if p < len(text) && text[p] != ')' {
		// 可选 Markdown 链接标题（"..." / '...' / (...)）。
		quote := text[p]
		closeQuote := quote
		if quote == '(' {
			closeQuote = ')'
		}
		if quote != '"' && quote != '\'' && quote != '(' {
			return "", 0, false
		}
		p++
		for p < len(text) && text[p] != closeQuote {
			if text[p] == '\\' && p+1 < len(text) {
				p += 2
				continue
			}
			if text[p] == '\n' || text[p] == '\r' {
				return "", 0, false
			}
			p++
		}
		if p >= len(text) || text[p] != closeQuote {
			return "", 0, false
		}
		p++
		for p < len(text) && (text[p] == ' ' || text[p] == '\t') {
			p++
		}
	}
	if p >= len(text) || text[p] != ')' {
		return "", 0, false
	}
	return dest, p + 1, dest != ""
}

const (
	a2uiBareStartBoundary = "([<：:，,;；（【《"
	a2uiBareStopChars     = "`\"'“”‘’<>[]{}，。！？；：、（）【】《》"
	a2uiBareEndBoundary   = "()[]{}<>,;:.!?。！？、，；：）】》"
)

func isBareA2UIPathStart(text string, index int) bool {
	if index > 0 {
		prev, _ := utf8.DecodeLastRuneInString(text[:index])
		if !isAgentFileReferenceWhitespace(prev) && !isAgentFileReferenceControl(prev) &&
			!strings.ContainsRune(a2uiBareStartBoundary, prev) {
			return false
		}
	}
	rest := text[index:]
	if len(rest) >= len("file:///") && strings.EqualFold(rest[:len("file:///")], "file:///") {
		return true
	}
	if rest[0] == '/' && (len(rest) == 1 || rest[1] != '/') {
		return true
	}
	return false
}

func scanBareA2UIPath(text string, start int) (string, int, bool) {
	enclosingParen := 0
	if start > 0 && text[start-1] == '(' {
		enclosingParen = 1
	}
	for i := start; i < len(text); {
		if i != start && isBareA2UIPathStart(text, i) {
			return "", 0, false
		}
		r, width := utf8.DecodeRuneInString(text[i:])
		if isAgentFileReferenceNewline(r) || isAgentFileReferenceControl(r) ||
			strings.ContainsRune(a2uiBareStopChars, r) || r == '?' || r == '#' {
			return "", 0, false
		}
		if enclosingParen > 0 {
			if r == '(' {
				enclosingParen++
			} else if r == ')' {
				enclosingParen--
				if enclosingParen == 0 {
					return "", 0, false
				}
			}
		}
		if r == '.' && len(text)-i >= len(a2uiArtifactExtension) &&
			strings.EqualFold(text[i:i+len(a2uiArtifactExtension)], a2uiArtifactExtension) {
			end := i + len(a2uiArtifactExtension)
			if isBareA2UIPathTerminator(text, end) {
				return text[start:end], end, true
			}
		}
		i += width
	}
	return "", 0, false
}

func isBareA2UIPathTerminator(text string, index int) bool {
	if index >= len(text) {
		return true
	}
	r, width := utf8.DecodeRuneInString(text[index:])
	if r == '.' {
		// 仅把句末或后接空白/标点的句点当作边界，避免把 .a2ui.jsonl.bak 截断成有效后缀。
		nextIdx := index + width
		if nextIdx >= len(text) {
			return true
		}
		next, _ := utf8.DecodeRuneInString(text[nextIdx:])
		return isAgentFileReferenceWhitespace(next) || isAgentFileReferenceControl(next) ||
			strings.ContainsRune(a2uiBareEndBoundary, next)
	}
	return isAgentFileReferenceWhitespace(r) || isAgentFileReferenceControl(r) ||
		strings.ContainsRune(a2uiBareEndBoundary, r)
}

// normalizeA2UIReference 校验单个 .a2ui.jsonl 引用并将其锚定到 workspaceRoot 内。
// 拒绝相对逃逸（..）、反斜杠、Windows 盘符、远端 URL、query/fragment、非空 file host
// 以及落在当前会话工作区之外的任何路径。
func normalizeA2UIReference(raw, workspaceRoot, configuredRoot string, allowRelative bool) (a2uiArtifactRef, bool) {
	token := strings.TrimSpace(raw)
	if token == "" || len(token) > 4096 || strings.ContainsAny(token, "\x00\r\n\\?#") ||
		strings.HasPrefix(token, "//") {
		return a2uiArtifactRef{}, false
	}

	var path string
	isFileURL := false
	if schemeIdx := strings.Index(token, "://"); schemeIdx >= 0 {
		if !strings.EqualFold(token[:schemeIdx], "file") {
			return a2uiArtifactRef{}, false
		}
		rest := token[schemeIdx+len("://"):]
		// 仅接受空 host 的本机 file:///... URI，拒绝 file://remote-host/...。
		if !strings.HasPrefix(rest, "/") {
			return a2uiArtifactRef{}, false
		}
		decoded, err := url.PathUnescape(rest)
		if err != nil || !utf8.ValidString(decoded) || strings.ContainsAny(decoded, "\x00\r\n\\") {
			return a2uiArtifactRef{}, false
		}
		path = decoded
		isFileURL = true
	} else {
		// 拒绝 mailto:/data:/javascript: 及 Windows 盘符（C:/...）。
		if colon := strings.IndexByte(token, ':'); colon >= 0 {
			slash := strings.IndexByte(token, '/')
			if slash < 0 || colon < slash {
				return a2uiArtifactRef{}, false
			}
		}
		if strings.HasPrefix(token, "~") {
			return a2uiArtifactRef{}, false
		}
		path = token
		if allowRelative && strings.IndexByte(path, '%') >= 0 {
			decoded, err := url.PathUnescape(path)
			if err != nil || !utf8.ValidString(decoded) || strings.ContainsAny(decoded, "\x00\r\n\\") {
				return a2uiArtifactRef{}, false
			}
			path = decoded
		}
	}

	if path == "" || strings.ContainsAny(path, "\x00\r\n\\") {
		return a2uiArtifactRef{}, false
	}
	// 必须在 filepath.Clean 之前拒绝任何 ".." 段，防止词法折叠绕过目录边界。
	for _, part := range strings.Split(path, "/") {
		if part == ".." {
			return a2uiArtifactRef{}, false
		}
	}

	cleaned := filepath.Clean(path)
	base := filepath.Base(cleaned)
	if len(base) <= len(a2uiArtifactExtension) ||
		!strings.EqualFold(base[len(base)-len(a2uiArtifactExtension):], a2uiArtifactExtension) {
		return a2uiArtifactRef{}, false
	}

	var rel string
	if filepath.IsAbs(cleaned) {
		var ok bool
		rel, ok = strictRelPathWithin(workspaceRoot, cleaned)
		if !ok && configuredRoot != "" && configuredRoot != workspaceRoot {
			rel, ok = strictRelPathWithin(configuredRoot, cleaned)
		}
		if !ok {
			return a2uiArtifactRef{}, false
		}
	} else {
		if !allowRelative || isFileURL || cleaned == "." || cleaned == ".." ||
			strings.HasPrefix(cleaned, ".."+string(filepath.Separator)) {
			return a2uiArtifactRef{}, false
		}
		rel = cleaned
	}

	absPath := filepath.Join(workspaceRoot, rel)
	verifiedRel, ok := strictRelPathWithin(workspaceRoot, absPath)
	if !ok {
		return a2uiArtifactRef{}, false
	}
	relSlash := filepath.ToSlash(verifiedRel)
	if relSlash == "" || relSlash == "." || strings.HasPrefix(relSlash, "/") ||
		strings.Contains(relSlash, "\\") {
		return a2uiArtifactRef{}, false
	}
	return a2uiArtifactRef{
		absPath: absPath,
		relPath: relSlash,
	}, true
}

func strictRelPathWithin(root, target string) (string, bool) {
	if root == "" || target == "" || !filepath.IsAbs(root) || !filepath.IsAbs(target) {
		return "", false
	}
	rel, err := filepath.Rel(root, target)
	if err != nil || rel == "." || rel == ".." || filepath.IsAbs(rel) ||
		strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", false
	}
	return rel, true
}
