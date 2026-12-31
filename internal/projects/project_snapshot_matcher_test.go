package projects

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func TestCanonicalPathSnapshotMatcherBuildsOnDistinctPaths(t *testing.T) {
	base := t.TempDir()
	project := Project{ID: "project", Path: base, RealPath: base}
	matcher := NewCanonicalPathSnapshotMatcher([]Project{project})
	first := filepath.Join(base, "first")
	for _, path := range []string{first, first + string(os.PathSeparator) + ".", first} {
		if got, ok := matcher.Match(path); !ok || got != project {
			t.Fatalf("first path match = %+v, %v", got, ok)
		}
		if matcher.roots != nil {
			t.Fatal("one canonical directory should not build an index")
		}
	}
	if _, ok := matcher.Match("relative"); ok || matcher.roots != nil {
		t.Fatal("relative query should not match or build an index")
	}
	if got, ok := matcher.Match(filepath.Join(base, "second")); !ok || got != project {
		t.Fatalf("second path match = %+v, %v", got, ok)
	}
	wantIndex := runtime.GOOS != "windows" && runtime.GOOS != "plan9"
	if indexed := matcher.roots != nil; indexed != wantIndex {
		t.Fatalf("index built = %v, want %v", indexed, wantIndex)
	}
}

func FuzzCanonicalPathSnapshotMatchesLinear(f *testing.F) {
	base := f.TempDir()
	parent := filepath.Join(base, "workspace")
	nested := filepath.Join(parent, "nested")
	alias := filepath.Join(base, "alias")
	separator := string(os.PathSeparator)
	root := filepath.VolumeName(base) + separator
	f.Add(parent, nested, filepath.Join(nested, "child"))
	f.Add(parent, alias, filepath.Join(base, "workspace-sibling"))
	f.Add(parent+separator+".", alias, filepath.Join(parent, "child"))
	f.Add(parent, alias, parent+separator+"nested"+separator+"..")
	f.Add(root, alias, root)
	f.Add(root, alias, filepath.Join(base, "other"))
	f.Add("relative", ".", filepath.Join(base, "other"))
	f.Add("", "", "relative")
	if runtime.GOOS == "windows" {
		f.Add(parent, nested, `\\?\`+filepath.Join(nested, "child"))
	}

	f.Fuzz(func(t *testing.T, path, realPath, query string) {
		configured := []Project{
			{ID: "unavailable", Path: query, RealPath: query, Missing: true},
			{ID: "first", Path: path, RealPath: realPath},
			{ID: "second", Path: realPath, RealPath: path},
			{ID: "parent", Path: parent},
		}
		matcher := NewCanonicalPathSnapshotMatcher(configured)
		// The first two distinct absolute paths trigger index creation on Unix
		// even when the fuzz-generated query itself is empty or relative.
		for _, candidate := range []string{base, nested, query, path, realPath, root} {
			want, wantOK := MatchCanonicalPathInList(configured, candidate)
			got, gotOK := matcher.Match(candidate)
			if got != want || gotOK != wantOK {
				t.Fatalf("match(%q) with roots (%q, %q) = %+v, %v; linear = %+v, %v", candidate, path, realPath, got, gotOK, want, wantOK)
			}
		}
	})
}
