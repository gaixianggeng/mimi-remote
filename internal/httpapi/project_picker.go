package httpapi

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

// 元数据只属于列表响应，不能改变 Registry 的可比性、索引或其他 API 的项目语义。
type pickerProject struct {
	projects.Project
	CanonicalPath       string     `json:"canonical_path,omitempty"`
	IsScanRoot          bool       `json:"is_scan_root,omitempty"`
	IsGitRepo           bool       `json:"is_git_repo,omitempty"`
	LastSessionAt       *time.Time `json:"last_session_at,omitempty"`
	SessionSources      []string   `json:"session_sources,omitempty"`
	FoldedWorktreeCount int        `json:"folded_worktree_count,omitempty"`
	WorktreeOfProjectID string     `json:"worktree_of_project_id,omitempty"`
	ModifiedAt          *time.Time `json:"modified_at,omitempty"`
}

type projectPickerProbe struct {
	mu      sync.Mutex
	current *pickerRequest
}

type pickerRequest struct {
	done chan struct{}
	rows []pickerProject
}

// 网络盘上的 Stat/Read 不能靠 context 中止。并发刷新共享一次探测，超时退回
// 纯内存快照。即使系统调用卡住，每个 Router 也至多保留一个探测任务。
func (r *Router) pickerProjects(ctx context.Context) []pickerProject {
	probe := &r.projectPicker
	probe.mu.Lock()
	request := probe.current
	if request == nil {
		request = &pickerRequest{done: make(chan struct{})}
		probe.current = request
		go func() {
			budget, cancel := context.WithTimeout(context.Background(), 350*time.Millisecond)
			defer cancel()
			list := r.projects.List()
			request.rows = r.describeProjects(budget, list)
			probe.mu.Lock()
			probe.current = nil
			close(request.done)
			probe.mu.Unlock()
		}()
	}
	probe.mu.Unlock()
	select {
	case <-request.done:
		return request.rows
	case <-ctx.Done():
	case <-time.After(450 * time.Millisecond):
	}
	return basicPickerProjects(r.projects.ListCached())
}

func basicPickerProjects(list []projects.Project) []pickerProject {
	rows := make([]pickerProject, len(list))
	for i, p := range list {
		rows[i].Project = p
	}
	return rows
}

func pickerPathKey(path string) string {
	clean := filepath.Clean(path)
	if runtime.GOOS == "windows" {
		if local, ok := strings.CutPrefix(clean, `\\?\`); ok && len(filepath.VolumeName(local)) == 2 {
			clean = local
		}
		return strings.ToLower(clean)
	}
	return clean
}

type pickerIndex struct {
	byID      map[string]*pickerProject
	byPath    map[string]*pickerProject
	checkouts map[string]*pickerProject
	managed   map[string]managedWorktree
	browse    []string
	matcher   projects.CanonicalPathSnapshotMatcher
}

func (r *Router) describeProjects(ctx context.Context, list []projects.Project) []pickerProject {
	rows := basicPickerProjects(list)
	index := pickerIndex{
		byID: make(map[string]*pickerProject), byPath: make(map[string]*pickerProject),
		checkouts: make(map[string]*pickerProject), matcher: projects.NewCanonicalPathSnapshotMatcher(list),
		browse: r.canonicalBrowseRootsSnapshot(),
	}
	scanRoots := make(map[string]bool)
	for _, root := range r.cfg.ScanRoots {
		if abs, err := filepath.Abs(root); err == nil {
			scanRoots[pickerPathKey(abs)] = true
			if real, err := filepath.EvalSymlinks(abs); err == nil {
				scanRoots[pickerPathKey(real)] = true
			}
		}
	}
	for i := range rows {
		p := &rows[i]
		p.IsScanRoot = scanRoots[pickerPathKey(p.Path)] || scanRoots[pickerPathKey(p.RealPath)]
		if p.Missing || ctx.Err() != nil {
			continue
		}
		if p.RealPath != p.Path {
			p.CanonicalPath = p.RealPath
		}
		if stat, err := os.Stat(p.RealPath); err == nil {
			modified := stat.ModTime().UTC()
			if modified.Year() >= 1 && modified.Year() <= 9999 {
				p.ModifiedAt = &modified
			}
		}
		marker := filepath.Join(p.RealPath, ".git")
		if git, err := os.Lstat(marker); err == nil {
			p.IsGitRepo = git.IsDir() || (git.Mode().IsRegular() &&
				strings.HasPrefix(string(pickerReadFile(marker, 8192)), "gitdir:"))
		}
		index.byID[p.ID] = p
		index.byPath[pickerPathKey(p.RealPath)] = p
	}
	epoch := r.managedWorktreeLifecycleEpoch.Load()
	index.managed = r.pickerManagedWorktrees(ctx, index.byID)
	for _, wt := range index.managed {
		checkout, ok := storedManagedWorktreeCheckoutPath(wt)
		if !ok {
			checkout = wt.Path
		}
		index.fold(checkout, index.byID[wt.RootProject.ID])
	}
	for i := range rows {
		p := &rows[i]
		if p.IsGitRepo && ctx.Err() == nil {
			index.linkedRepository(p.RealPath)
		}
	}
	r.visitProjectActivity(ctx, func(cwd, source string, at time.Time) {
		if ctx.Err() != nil || at.Unix() <= 0 || at.Year() > 9999 || !filepath.IsAbs(cwd) || len(cwd) > 8192 {
			return
		}
		real, err := filepath.EvalSymlinks(cwd)
		if err != nil {
			return
		}
		if info, err := os.Stat(real); err != nil || !info.IsDir() {
			return
		}
		p := index.activityProject(real)
		if p == nil {
			return
		}
		if p.LastSessionAt == nil || p.LastSessionAt.Before(at) {
			p.LastSessionAt = &at
		}
		if !slices.Contains(p.SessionSources, source) {
			p.SessionSources = append(p.SessionSources, source)
			slices.Sort(p.SessionSources)
		}
	})
	// 扫描期间发生删除/撤权时，不能发布使用旧 registry 算出的摘要。
	if epoch != r.managedWorktreeLifecycleEpoch.Load() {
		return basicPickerProjects(list)
	}
	return rows
}

func (idx *pickerIndex) fold(checkout string, main *pickerProject) {
	key := pickerPathKey(checkout)
	if main == nil || sameFilesystemPath(main.RealPath, checkout) || idx.checkouts[key] != nil {
		return
	}
	idx.checkouts[key] = main
	main.FoldedWorktreeCount++
	if p := idx.byPath[key]; p != nil {
		p.WorktreeOfProjectID = main.ID
	}
}

func (idx *pickerIndex) activityProject(cwd string) *pickerProject {
	// .git 只描述归属，不能用来授权。先验证真实 cwd，再在授权边界内向上找最近的仓库。
	project, ok := idx.matcher.Match(cwd)
	if wt, found := managedWorktreeForPathInMap(idx.managed, cwd); found {
		return idx.byID[wt.RootProject.ID]
	}
	if !ok && !realPathWithinAny(idx.browse, cwd) {
		return nil
	}
	for dir, depth := cwd, 0; depth < 32; dir, depth = filepath.Dir(dir), depth+1 {
		if !(ok && realPathWithin(project.RealPath, dir)) && !realPathWithinAny(idx.browse, dir) {
			break
		}
		if main := idx.checkouts[pickerPathKey(dir)]; main != nil {
			return main
		}
		if _, err := os.Lstat(filepath.Join(dir, ".git")); err == nil {
			if main := idx.linkedRepository(dir); main != nil {
				return main
			}
			break
		}
		if dir == filepath.Dir(dir) {
			break
		}
	}
	return idx.byID[project.ID]
}

// 只允许读取已授权主仓库 .git/worktrees/<name>/commondir，防止 .git 文件
// 指向任意系统文件。标准 Git 的两个指针都可能是相对路径。
func (idx *pickerIndex) linkedRepository(dir string) *pickerProject {
	data := pickerReadFile(filepath.Join(dir, ".git"), 8192)
	target, ok := strings.CutPrefix(strings.TrimSpace(string(data)), "gitdir:")
	if !ok {
		return nil
	}
	gitDir := strings.TrimSpace(target)
	if !filepath.IsAbs(gitDir) {
		gitDir = filepath.Join(dir, gitDir)
	}
	gitDir, err := filepath.EvalSymlinks(gitDir)
	if err != nil {
		return nil
	}
	worktrees := filepath.Dir(gitDir)
	common := filepath.Dir(worktrees)
	main := idx.byPath[pickerPathKey(filepath.Dir(common))]
	if main == nil || filepath.Base(worktrees) != "worktrees" || filepath.Base(common) != ".git" {
		return nil
	}
	ref := strings.TrimSpace(string(pickerReadFile(filepath.Join(gitDir, "commondir"), 8192)))
	if ref == "" {
		return nil
	}
	if !filepath.IsAbs(ref) {
		ref = filepath.Join(gitDir, ref)
	}
	if !sameFilesystemPath(filepath.Clean(ref), common) {
		return nil
	}
	idx.fold(dir, main)
	return main
}

// 不能复用普通 worktree 列表：它会迁移旧登记、调用 git 并刷新使用时间。
// 热表覆盖同路径的磁盘记录。只信任仍映射至原规范路径、未撤权且主项目仍有效的登记。
func (r *Router) pickerManagedWorktrees(ctx context.Context, allowed map[string]*pickerProject) map[string]managedWorktree {
	items := make(map[string]managedWorktree)
	if root, err := r.worktreesRoot(); err == nil {
		dir := filepath.Join(root, "registry")
		for _, entry := range pickerReadDir(dir, 512) {
			if ctx.Err() != nil {
				break
			}
			if strings.HasSuffix(entry.Name(), ".json") {
				var wt managedWorktree
				if json.Unmarshal(pickerReadFile(filepath.Join(dir, entry.Name()), 64<<10), &wt) == nil {
					items[wt.Path] = wt
				}
			}
		}
	}
	r.managedWorktreesMu.Lock()
	for path, wt := range r.managedWorktrees {
		items[path] = wt
	}
	r.managedWorktreesMu.Unlock()
	for path, wt := range items {
		if ctx.Err() != nil || !filepath.IsAbs(path) || allowed[wt.RootProject.ID] == nil || r.isManagedWorktreeRevokedPath(path) {
			delete(items, path)
			continue
		}
		real, err := filepath.EvalSymlinks(path)
		if err != nil || !sameFilesystemPath(real, path) {
			delete(items, path)
			continue
		}
		if info, err := os.Stat(real); err != nil || !info.IsDir() {
			delete(items, path)
		}
	}
	return items
}
