package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

func populateBrowseFiles(t testing.TB, root string, count int) {
	t.Helper()
	for i := 0; i < count; i++ {
		if err := os.WriteFile(filepath.Join(root, fmt.Sprintf("%05d.txt", i)), nil, 0600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestDirectoryListAppliesLimitAfterDirectoryPriority(t *testing.T) {
	server := newTestServer(t)
	root := configuredProjectPath(t, server.handler)
	_, empty := listDirectories(t, server.handler, root)
	if len(directoryEntryNames(t, empty)) != 0 || empty["truncated"] == true {
		t.Fatal("empty directory should return an empty array without truncation")
	}
	populateBrowseFiles(t, root, maxDirectoryListEntries)
	for _, name := range []string{"node_modules", ".hidden"} {
		if err := os.Mkdir(filepath.Join(root, name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	_, full := listDirectories(t, server.handler, root)
	if len(directoryEntryNames(t, full)) != maxDirectoryListEntries || full["truncated"] == true {
		t.Fatal("hidden entries must not count towards truncation")
	}
	if err := os.Mkdir(filepath.Join(root, "z-project"), 0700); err != nil {
		t.Fatal(err)
	}
	_, page := listDirectories(t, server.handler, root)
	names := directoryEntryNames(t, page)
	if len(names) != maxDirectoryListEntries || page["truncated"] != true {
		t.Fatal("expected a truncated full page")
	}
	if names[0] != "z-project" || names[1] != "00000.txt" || names[len(names)-1] != "00998.txt" {
		t.Fatalf("wrong page, got first=%q second=%q last=%q", names[0], names[1], names[len(names)-1])
	}
	_, repeat := listDirectories(t, server.handler, root)
	if !slices.Equal(names, directoryEntryNames(t, repeat)) {
		t.Fatal("repeated browse should return the same page")
	}
}

func TestDirectoryListLinkVisibilityAtLimit(t *testing.T) {
	server := newTestServer(t)
	root := configuredProjectPath(t, server.handler)
	requireTestSymlink(t, t.TempDir(), filepath.Join(root, "outside"))
	requireTestSymlink(t, filepath.Join(root, "missing"), filepath.Join(root, "broken"))
	populateBrowseFiles(t, root, maxDirectoryListEntries)
	_, full := listDirectories(t, server.handler, root)
	if full["truncated"] == true {
		t.Fatal("inaccessible links must not count towards truncation")
	}
	requireTestSymlink(t, root, filepath.Join(root, "z-alias"))
	_, page := listDirectories(t, server.handler, root)
	if names := directoryEntryNames(t, page); len(names) != maxDirectoryListEntries || names[0] != "z-alias" || page["truncated"] != true {
		t.Fatal("directory link inside the allowed root must outrank regular files")
	}
}

func BenchmarkDirectoryList(b *testing.B) {
	for _, size := range []int{32, 1000, 20000} {
		b.Run(fmt.Sprintf("%d", size), func(b *testing.B) {
			root := b.TempDir()
			populateBrowseFiles(b, root, size)
			if err := os.Mkdir(filepath.Join(root, "z-project"), 0700); err != nil {
				b.Fatal(err)
			}
			cfg := config.Config{Projects: []config.ProjectConfig{{ID: "demo", Name: "Demo", Path: root}}}
			registry, err := projects.NewRegistry(cfg.Projects)
			if err != nil {
				b.Fatal(err)
			}
			router := &Router{cfg: cfg, projects: registry}
			payload, err := json.Marshal(directoryListRequest{Path: root})
			if err != nil {
				b.Fatal(err)
			}
			b.ReportAllocs()
			for b.Loop() {
				rec := httptest.NewRecorder()
				req := httptest.NewRequest(http.MethodPost, "/api/directories/list", bytes.NewReader(payload))
				router.directoryListHandler(rec, req)
				if rec.Code != http.StatusOK {
					b.Fatalf("status=%d", rec.Code)
				}
			}
		})
	}
}

func TestDirectoryListSortsBeforeTruncatingDirectoryOnlyPage(t *testing.T) {
	server := newTestServer(t)
	root := configuredProjectPath(t, server.handler)
	for i := 0; i < maxDirectoryListEntries; i++ {
		if err := os.Mkdir(filepath.Join(root, fmt.Sprintf("Z-%04d", i)), 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Mkdir(filepath.Join(root, "alpha"), 0700); err != nil {
		t.Fatal(err)
	}
	_, body := listDirectories(t, server.handler, root)
	names := directoryEntryNames(t, body)
	if len(names) != maxDirectoryListEntries || names[0] != "alpha" || names[len(names)-1] != "Z-0998" || body["truncated"] != true {
		t.Fatal("raw filesystem order must not decide the last visible directory")
	}
}

func TestDirectoryListBreaksCaseTiesByOriginalName(t *testing.T) {
	a := directoryEntry{Name: "Demo", foldedName: "demo", IsDir: true}
	b := directoryEntry{Name: "demo", foldedName: "demo", IsDir: true}
	if compareDirectoryEntries(a, b) >= 0 || compareDirectoryEntries(b, a) <= 0 || compareDirectoryEntries(a, a) != 0 {
		t.Fatal("unstable sorting for equal folded names")
	}
}

func TestDirectoryListHonorsCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	// 已取消时连目录都不需要打开，尤其避免阻塞在不可用的网络盘上。
	if _, _, err := newTestServer(t).router.listDirectory(ctx, filepath.Join(t.TempDir(), "missing")); !errors.Is(err, context.Canceled) {
		t.Fatalf("canceled browse returned %v", err)
	}
}
