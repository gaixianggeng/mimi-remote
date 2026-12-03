package projects

import (
	"path/filepath"
	"runtime"
)

// CanonicalPathSnapshotMatcher matches paths against a single, immutable list
// of refreshed projects. It never reads or updates the registry.
type CanonicalPathSnapshotMatcher struct {
	snapshot  []Project
	firstPath string
	roots     map[string]int
}

func NewCanonicalPathSnapshotMatcher(snapshot []Project) CanonicalPathSnapshotMatcher {
	return CanonicalPathSnapshotMatcher{snapshot: snapshot}
}

func (m *CanonicalPathSnapshotMatcher) Match(canonicalPath string) (Project, bool) {
	// Windows uses case-insensitive component and volume matching. Plan 9 has
	// additional absolute path forms. Keep their native filepath.Rel semantics.
	if len(m.snapshot) == 0 || runtime.GOOS == "windows" || runtime.GOOS == "plan9" {
		return MatchCanonicalPathInList(m.snapshot, canonicalPath)
	}
	path := filepath.Clean(canonicalPath)
	if !filepath.IsAbs(path) {
		return Project{}, false
	}
	if m.roots == nil {
		// The gateway already memoizes repeated directory probes. Avoid an
		// index allocation for a page that only resolves one canonical path.
		if m.firstPath == "" || m.firstPath == path {
			m.firstPath = path
			return MatchCanonicalPathInList(m.snapshot, path)
		}
		m.indexRoots()
	}
	// With clean, slash-rooted absolute paths, filepath.Rel accepts exactly
	// the path and its component ancestors. Their lengths strictly decrease.
	for {
		if index, ok := m.roots[path]; ok {
			return m.snapshot[index], true
		}
		parent := filepath.Dir(path)
		if parent == path {
			return Project{}, false
		}
		path = parent
	}
}

func (m *CanonicalPathSnapshotMatcher) indexRoots() {
	m.roots = make(map[string]int, len(m.snapshot))
	for index, project := range m.snapshot {
		if project.Missing {
			continue
		}
		for _, candidate := range []string{project.RealPath, project.Path} {
			root := filepath.Clean(candidate)
			// A relative root does not match an absolute query via filepath.Rel.
			if !filepath.IsAbs(root) {
				continue
			}
			if _, seen := m.roots[root]; !seen {
				m.roots[root] = index
			}
		}
	}
}
