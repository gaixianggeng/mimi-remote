package httpapi

import (
	"container/heap"
	"context"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

// maxDirectoryListEntries 限制单次目录浏览响应的条目数，避免异常巨大的目录拖垮 iPad 端渲染。
const maxDirectoryListEntries = 1000

type directoryListRequest struct {
	Path string `json:"path"`
}

type directoryRoot struct {
	Name string `json:"name"`
	Path string `json:"path"`
}

type directoryListResponse struct {
	Roots      []directoryRoot  `json:"roots,omitempty"`
	Path       string           `json:"path"`
	ParentPath *string          `json:"parent_path"`
	Entries    []directoryEntry `json:"entries"`
	Truncated  bool             `json:"truncated,omitempty"`
}

type directoryEntry struct {
	Name       string `json:"name"`
	Path       string `json:"path"`
	IsDir      bool   `json:"is_dir"`
	CanOpen    bool   `json:"can_open"`
	CanBrowse  bool   `json:"can_browse"`
	CanPreview bool   `json:"can_preview,omitempty"`

	// 缓存排序键。扫描和响应共用一页，补全路径时释放，避免复制整个列表。
	foldedName string
}

// 列表项和上级路径是文件系统返回的绝对路径，末尾空白属于名字。
// 空输入和手动填写的相对路径沿用原来的清理规则。
func browserRequestPath(raw string) string {
	if filepath.IsAbs(raw) {
		return raw
	}
	return strings.TrimSpace(raw)
}

func (r *Router) browserPathScope(path string) (gatewayScope, bool) {
	scope, _, ok := r.gatewayScopeForExactPathWithPendingUse(path, false)
	return scope, ok
}

// 已安装的客户端会在打开工作区前清理输入框两端的空白。对这种目录使用
// 带分隔符的等价写法，保护最后一个路径分量。授权和工作区 ID 仍按真实路径计算。
func clientDirectoryPath(path string) string {
	// Foundation 的 whitespacesAndNewlines 还包含 Go 的 TrimSpace 不处理的 U+200B。
	if filepath.IsAbs(path) && (strings.TrimSpace(path) != path || strings.HasSuffix(path, "\u200b")) {
		return path + string(filepath.Separator)
	}
	return path
}

// directoryListHandler 只服务于“选择工作区/预览文件”的轻量浏览：仅列一级内容、不递归，
// 复用 projects/browse/worktree allowlist 作为边界，不开放成通用文件管理接口。
func (r *Router) directoryListHandler(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodPost {
		methodNotAllowed(w)
		return
	}

	var payload directoryListRequest
	if !decodeJSONRequest(w, req, &payload) || req.Context().Err() != nil {
		return
	}

	path := browserRequestPath(payload.Path)
	if path == "" {
		path = r.defaultBrowseRoot()
		if path == "" {
			writeError(w, http.StatusBadRequest, "path 不能为空（服务端未配置 browse_roots/scan_roots，无默认浏览根）")
			return
		}
	}
	scope, ok := r.browserPathScope(path)
	if !ok {
		// 与 workspace resolve 一致：不区分“不存在”和“不在 allowlist 内”，避免变成文件系统探测接口。
		writeError(w, http.StatusForbidden, "路径不在允许范围内或不可访问")
		return
	}
	realPath := scope.realPath
	stat, err := os.Stat(realPath)
	if err != nil {
		if msg, ok := pathAccessDeniedMessage(err); ok {
			writeError(w, http.StatusForbidden, msg)
			return
		}
		writeError(w, http.StatusForbidden, "路径不在允许范围内或不可访问")
		return
	}
	if !stat.IsDir() {
		writeError(w, http.StatusBadRequest, "路径不是目录")
		return
	}
	entries, truncated, err := r.listDirectory(req.Context(), realPath)
	if req.Context().Err() != nil {
		return
	}
	if err != nil {
		if msg, ok := pathAccessDeniedMessage(err); ok {
			writeError(w, http.StatusForbidden, msg)
			return
		}
		writeError(w, http.StatusForbidden, "路径不在允许范围内或不可访问")
		return
	}

	writeJSON(w, http.StatusOK, directoryListResponse{
		Roots:      r.directoryRoots(req.Context()),
		Path:       clientDirectoryPath(realPath),
		ParentPath: r.browsableParent(realPath),
		Entries:    entries,
		Truncated:  truncated,
	})
}

func compareDirectoryEntries(a, b directoryEntry) int {
	if a.IsDir != b.IsDir {
		if a.IsDir {
			return -1
		}
		return 1
	}
	if order := strings.Compare(a.foldedName, b.foldedName); order != 0 {
		return order
	}
	return strings.Compare(a.Name, b.Name)
}

// File.ReadDir 按文件系统顺序分批返回。溢出后，最大堆顶是本页优先级最低的一项。
type directoryPage []directoryEntry

func (p directoryPage) Len() int           { return len(p) }
func (p directoryPage) Less(i, j int) bool { return compareDirectoryEntries(p[i], p[j]) > 0 }
func (p directoryPage) Swap(i, j int)      { p[i], p[j] = p[j], p[i] }
func (p *directoryPage) Push(x any)        { *p = append(*p, x.(directoryEntry)) }
func (p *directoryPage) Pop() any {
	last := len(*p) - 1
	x := (*p)[last]
	(*p)[last] = directoryEntry{}
	*p = (*p)[:last]
	return x
}

func (r *Router) listDirectory(ctx context.Context, root string) ([]directoryEntry, bool, error) {
	if err := ctx.Err(); err != nil {
		return nil, false, err
	}
	dir, err := os.Open(root)
	if err != nil {
		return nil, false, err
	}
	defer dir.Close()

	var page directoryPage
	truncated := false
	for {
		if err := ctx.Err(); err != nil {
			return nil, false, err
		}
		batch, readErr := dir.ReadDir(maxDirectoryListEntries)
		if readErr != nil && readErr != io.EOF {
			return nil, false, readErr
		}
		if page == nil {
			page = make(directoryPage, 0, len(batch))
		}
		for _, entry := range batch {
			name := entry.Name()
			if skipBrowseDir(name) {
				continue
			}
			if truncated && page[0].IsDir && entry.Type().IsRegular() {
				// 堆顶已是目录，整页都是目录。普通文件不可能入选。
				continue
			}
			candidate := directoryEntry{Name: name, foldedName: strings.ToLower(name), IsDir: entry.IsDir()}
			if entry.Type()&fs.ModeSymlink != 0 {
				// 已确认截断，且即使按目录排名也进不了前一页时，跳过链接解析。
				candidate.IsDir = true
				if truncated && compareDirectoryEntries(candidate, page[0]) >= 0 {
					continue
				}
				if err := ctx.Err(); err != nil {
					return nil, false, err
				}
				resolved, err := filepath.EvalSymlinks(filepath.Join(root, name))
				if err != nil || !r.allowedRealPath(resolved) {
					continue
				}
				info, err := os.Stat(resolved)
				if err != nil || (!info.IsDir() && !info.Mode().IsRegular()) {
					continue
				}
				candidate.IsDir = info.IsDir()
			} else if !candidate.IsDir && !entry.Type().IsRegular() {
				continue
			}

			if len(page) < maxDirectoryListEntries {
				page = append(page, candidate)
				continue
			}
			if !truncated {
				truncated = true
				heap.Init(&page)
			}
			if compareDirectoryEntries(candidate, page[0]) < 0 {
				page[0] = candidate
				heap.Fix(&page, 0)
			}
		}
		if readErr == io.EOF {
			break
		}
	}
	slices.SortFunc(page, compareDirectoryEntries)
	for i := range page {
		entry := &page[i]
		entry.foldedName = ""
		entry.Path = filepath.Join(root, entry.Name)
		if entry.IsDir {
			entry.Path = clientDirectoryPath(entry.Path)
		}
		entry.CanOpen = entry.IsDir
		entry.CanBrowse = entry.IsDir
		entry.CanPreview = !entry.IsDir
	}
	return page, truncated, nil
}

// defaultBrowseRoot 让 iPad 端不带 path 也能进入浏览：优先第一个 browse root，
// 没配置时退回第一个 scan root。
func (r *Router) defaultBrowseRoot() string {
	for _, roots := range [][]string{r.cfg.BrowseRoots, r.cfg.ScanRoots} {
		for _, root := range roots {
			value := strings.TrimSpace(root)
			if value == "" {
				continue
			}
			abs, err := filepath.Abs(value)
			if err != nil {
				continue
			}
			return abs
		}
	}
	return ""
}

// allowedRealPath 判断已 canonical 化的路径是否在授权边界（projects ∪ browse_roots）内。
func (r *Router) allowedRealPath(realPath string) bool {
	if _, ok := r.projects.FindByPath(realPath); ok {
		return true
	}
	return r.realPathInBrowseRoots(realPath)
}

func (r *Router) browsableParent(realPath string) *string {
	parent := filepath.Dir(realPath)
	if parent == realPath {
		return nil
	}
	if !r.allowedRealPath(parent) {
		return nil
	}
	parent = clientDirectoryPath(parent)
	return &parent
}

// skipBrowseDir 与项目扫描的隐藏规则保持同一口径：隐藏目录、macOS Library 和常见缓存目录
// 不出现在浏览列表里；确有需要时仍可手输完整路径打开。
func skipBrowseDir(name string) bool {
	if strings.HasPrefix(name, ".") {
		return true
	}
	switch name {
	case "Library", "node_modules", "vendor", "dist", "build", "target", "tmp", "temp":
		return true
	default:
		return false
	}
}

// 浏览根、扫描根按配置顺序保留。显式项目只补充尚不可达的路径，绝不把授权扩到父目录。
func (r *Router) directoryRoots(ctx context.Context) []directoryRoot {
	var roots []directoryRoot
	var covered []string
	seen := make(map[string]bool)
	add := func(raw string, project bool) {
		if raw == "" || ctx.Err() != nil {
			return
		}
		abs, err := filepath.Abs(raw)
		if err != nil {
			return
		}
		real, err := filepath.EvalSymlinks(abs)
		if err != nil || seen[pickerPathKey(real)] || (project && realPathWithinAny(covered, real)) {
			return
		}
		info, err := os.Stat(real)
		if err != nil || !info.IsDir() || !r.allowedRealPath(real) {
			return
		}
		seen[pickerPathKey(real)] = true
		covered = append(covered, real)
		roots = append(roots, directoryRoot{Name: filepath.Base(real), Path: clientDirectoryPath(real)})
	}
	for _, group := range [][]string{r.cfg.BrowseRoots, r.cfg.ScanRoots} {
		for _, path := range group {
			add(strings.TrimSpace(path), false)
		}
	}
	// 父目录排在子目录之前，避免项目名称排序让覆盖范围随名称变化。
	list := r.projects.ListCached()
	slices.SortStableFunc(list, func(a, b projects.Project) int {
		return strings.Compare(pickerPathKey(a.RealPath), pickerPathKey(b.RealPath))
	})
	for _, p := range list {
		if !realPathWithinAny(covered, p.RealPath) {
			add(p.Path, true)
		}
	}
	return roots
}
