package projects

import (
	"fmt"
	"path/filepath"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/config"
)

func FuzzRegistryCanonicalPathMatch(f *testing.F) {
	f.Add([]byte{})
	f.Add([]byte{0x00, 0x11, 0x21, 0x13, 0x41, 0x55})
	f.Add([]byte{0x22, 0x22, 0x22})
	f.Add([]byte{0x12, 0x23, 0x34})

	base := f.TempDir()
	roots := []string{
		base,
		filepath.Join(base, "work"),
		filepath.Join(base, "work", "app"),
		filepath.Join(base, "work", "app-tools"),
		filepath.Join(base, "workspace"),
		filepath.Join(base, "WORK"),
	}
	f.Fuzz(func(t *testing.T, selections []byte) {
		if len(selections) > 16 {
			selections = selections[:16]
		}
		configs := make([]config.ProjectConfig, len(selections))
		for i, selection := range selections {
			configs[i] = config.ProjectConfig{
				ID:   fmt.Sprintf("project-%02d", i),
				Path: roots[int(selection&0x0f)%len(roots)],
			}
		}
		reg, err := NewRegistry(configs)
		if err != nil {
			t.Fatal(err)
		}
		for i, selection := range selections {
			project, _ := reg.GetCached(configs[i].ID)
			project.RealPath = roots[int(selection>>4)%len(roots)]
			project.Missing = selection&0x80 != 0
			reg.applyRefreshedProject(project, 1)
		}

		for _, root := range roots {
			for _, suffix := range []string{"", "leaf", filepath.Join("deep", "leaf")} {
				query := filepath.Join(root, suffix)
				want, wantOK, _ := reg.findByCleanPathWithGen(query)
				got, gotOK := reg.FindByCanonicalPathInMemory(query)
				if got != want || gotOK != wantOK {
					t.Fatalf("lookup %q got (%+v, %v), want (%+v, %v)", query, got, gotOK, want, wantOK)
				}
			}
		}
		if _, found := reg.FindByCanonicalPathInMemory(filepath.Dir(base)); found {
			t.Fatal("a parent of all registered paths must not match")
		}
	})
}

func TestRegistryCanonicalPathRefreshOrder(t *testing.T) {
	// Regression from cd5f58dd: a late observation cannot replace newer metadata.
	orders := [][3]int{{1, 2, 3}, {1, 3, 2}, {2, 1, 3}, {2, 3, 1}, {3, 1, 2}, {3, 2, 1}}
	base := t.TempDir()
	for _, order := range orders {
		t.Run(fmt.Sprint(order), func(t *testing.T) {
			reg, err := NewRegistry([]config.ProjectConfig{{ID: "demo", Path: filepath.Join(base, "configured")}})
			if err != nil {
				t.Fatal(err)
			}
			initial, _ := reg.GetCached("demo")
			var states [4]Project
			for seq := 1; seq < len(states); seq++ {
				states[seq] = initial
				states[seq].RealPath = filepath.Join(base, fmt.Sprintf("observed-%d", seq))
				states[seq].Missing = seq%2 == 1
			}
			latest := 0
			for _, seq := range order {
				latest = max(latest, seq)
				reg.applyRefreshedProject(states[seq], uint64(seq))
				if got, ok := reg.GetCached("demo"); !ok || got != states[latest] {
					t.Fatalf("cached project after observation %d got (%+v, %v), want %+v", seq, got, ok, states[latest])
				}
				for candidate := 1; candidate < len(states); candidate++ {
					path := filepath.Join(states[candidate].RealPath, "leaf")
					got, ok := reg.FindByCanonicalPathInMemory(path)
					if ok != (candidate == latest) || (ok && got != states[latest]) {
						t.Fatalf("observation %d: lookup for state %d got (%+v, %v), latest is %d", seq, candidate, got, ok, latest)
					}
				}
			}
		})
	}
}

func BenchmarkRegistryCanonicalPathLookup(b *testing.B) {
	for _, count := range []int{100, 1000} {
		b.Run(fmt.Sprint(count), func(b *testing.B) {
			base := b.TempDir()
			configs := make([]config.ProjectConfig, count)
			for i := range configs {
				id := fmt.Sprintf("project-%04d", i)
				configs[i] = config.ProjectConfig{ID: id, Path: filepath.Join(base, id)}
			}
			reg, err := NewRegistry(configs)
			if err != nil {
				b.Fatal(err)
			}
			queries := [4]string{
				filepath.Join(configs[0].Path, "Sources", "file"),
				filepath.Join(configs[count/2].Path, "Sources", "file"),
				filepath.Join(configs[count-1].Path, "Sources", "file"),
				filepath.Join(base, "other", "Sources", "file"),
			}
			b.ReportAllocs()
			i := 0
			for b.Loop() {
				_, ok := reg.FindByCanonicalPathInMemory(queries[i])
				if ok != (i < len(queries)-1) {
					b.Fatalf("incorrect result for query %d", i)
				}
				i = (i + 1) % len(queries)
			}
		})
	}
}
