package httpapi

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
)

func readPicker(t *testing.T, handler http.Handler) map[string]pickerProject {
	t.Helper()
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, authedRequest(t, http.MethodGet, "/api/projects", nil))
	var body struct{ Projects []pickerProject }
	if rec.Code != http.StatusOK || json.Unmarshal(rec.Body.Bytes(), &body) != nil {
		t.Fatalf("projects status=%d", rec.Code)
	}
	out := make(map[string]pickerProject)
	for _, p := range body.Projects {
		out[p.ID] = p
	}
	return out
}

func writePickerFile(t *testing.T, name, data string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(name), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(name, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
}

func pickerConfig(cfg *config.Config, home string) {
	cfg.AppServer.Transport = "local"
	cfg.Codex.Env["CODEX_HOME"] = home
	cfg.Claude.Env = map[string]string{"CLAUDE_CONFIG_DIR": home}
	cfg.Agy.Env = map[string]string{"MIMI_AGY_ADAPTER_STATE_DIR": home}
	cfg.WorktreesRoot = filepath.Join(home, "worktrees")
}

func TestProjectPickerFoldsOnlyAuthorizedCheckouts(t *testing.T) {
	f := newWorktreeCleanupFixture(t, 1)
	home, scan, browse, outside := t.TempDir(), t.TempDir(), t.TempDir(), t.TempDir()
	tree := filepath.Join(scan, "topic")
	local := filepath.Join(browse, "linked")
	unapproved := filepath.Join(outside, "hidden")
	for _, path := range []string{tree, local, unapproved} {
		runGitTestCommand(t, f.repo, "worktree", "add", "--detach", path, "HEAD")
	}
	subdir := filepath.Join(local, "nested")
	if err := os.Mkdir(subdir, 0700); err != nil {
		t.Fatal(err)
	}
	server := newTestServerWithConfig(t, func(cfg *config.Config) {
		pickerConfig(cfg, home)
		cfg.WorktreesRoot = f.worktreesRoot
		cfg.ScanRoots = []string{scan}
		cfg.BrowseRoots = []string{browse}
		cfg.Projects = []config.ProjectConfig{{ID: "repo", Path: f.repo}, {ID: "scan", Path: scan}, {ID: "topic", Path: tree}}
	})
	db, err := sql.Open("sqlite", filepath.Join(home, "state_5.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec("CREATE TABLE threads(cwd TEXT, updated_at_ms INTEGER, archived INTEGER)"); err != nil {
		t.Fatal(err)
	}
	for _, cwd := range []string{tree, subdir, f.worktrees[0].Path} {
		if _, err := db.Exec("INSERT INTO threads VALUES(?,1700000000000,0),(?,1800000000000,1)", cwd, cwd); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := db.Exec("INSERT INTO threads VALUES(?,1900000000000,0)", unapproved); err != nil {
		t.Fatal(err)
	}
	line, _ := json.Marshal(map[string]string{"type": "user", "cwd": tree, "timestamp": "2024-01-01T00:00:00Z"})
	writePickerFile(t, filepath.Join(home, "projects", "repo", "session.jsonl"), "bad input\n"+string(line))
	overlay, _ := json.Marshal(map[string]any{"version": 1, "sessions": map[string]any{
		"a": map[string]any{"cwd": f.worktrees[0].Path, "updatedAt": 1710000000},
		"b": map[string]any{"cwd": unapproved, "updatedAt": 1910000000},
	}})
	writePickerFile(t, filepath.Join(home, "overlay.json"), string(overlay))
	// 即使 git 完全不可用，现有工作树也必须能归并。清理夹具前由 t.Setenv 恢复 PATH。
	t.Setenv("PATH", t.TempDir())
	rows := readPicker(t, server.handler)
	main := rows["repo"]
	if len(rows) != 3 || !rows["scan"].IsScanRoot || rows["topic"].WorktreeOfProjectID != "repo" ||
		!main.IsGitRepo || main.ModifiedAt == nil || main.FoldedWorktreeCount != 3 ||
		rows["topic"].LastSessionAt != nil || rows["scan"].LastSessionAt != nil ||
		!slices.Equal(main.SessionSources, []string{"agy", "claude", "codex"}) ||
		main.LastSessionAt == nil || main.LastSessionAt.Unix() != 1710000000 {
		t.Fatalf("unexpected picker results: %+v", rows)
	}
	if rec, _ := listDirectories(t, server.handler, tree); rec.Code != http.StatusOK {
		t.Fatal("folding must not remove directory access")
	}
	if rec, _ := listDirectories(t, server.handler, unapproved); rec.Code != http.StatusForbidden {
		t.Fatal("a gitdir link must not grant access")
	}
}

func TestProjectPickerDegradesAndRejectsEscapingCWD(t *testing.T) {
	home, root, outside := t.TempDir(), t.TempDir(), t.TempDir()
	escaped := filepath.Join(root, "escape")
	requireTestSymlink(t, outside, escaped)
	server := newTestServerWithConfig(t, func(cfg *config.Config) {
		pickerConfig(cfg, home)
		cfg.Projects = []config.ProjectConfig{{ID: "safe", Path: root}, {ID: "gone", Path: filepath.Join(root, "missing")}}
	})
	writePickerFile(t, filepath.Join(home, "state_5.sqlite"), "broken")
	writePickerFile(t, filepath.Join(home, "projects", "stub", "bad.jsonl"), "incomplete")
	writePickerFile(t, filepath.Join(root, ".git"), strings.Repeat("x", 8193))
	for _, cwd := range []string{escaped, outside, "relative"} {
		line, _ := json.Marshal(map[string]string{"type": "assistant", "cwd": cwd, "timestamp": "2025-01-01T00:00:00Z"})
		writePickerFile(t, filepath.Join(home, "projects", "stub", "entry.jsonl"), string(line))
		rows := readPicker(t, server.handler)
		if len(rows) != 2 || !rows["gone"].Missing || rows["safe"].IsGitRepo || rows["safe"].LastSessionAt != nil || len(rows["safe"].SessionSources) != 0 {
			t.Fatal("invalid/out-of-scope history must not affect activity")
		}
	}
	// 正在等待的探测不能让取消的请求卡住。
	server.router.projectPicker.current = &pickerRequest{done: make(chan struct{})}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if len(server.router.pickerProjects(ctx)) != 2 {
		t.Fatal("expected cached projects on cancellation")
	}
}

func TestDirectoryRootsStableScopedAndSwitchable(t *testing.T) {
	browse, scan, explicit := t.TempDir(), t.TempDir(), t.TempDir()
	child := filepath.Join(scan, "child")
	if err := os.Mkdir(child, 0700); err != nil {
		t.Fatal(err)
	}
	server := newTestServerWithConfig(t, func(cfg *config.Config) {
		cfg.BrowseRoots = []string{browse, browse}
		cfg.ScanRoots = []string{scan, browse}
		cfg.Projects = []config.ProjectConfig{{ID: "s", Path: scan}, {ID: "c", Path: child}, {ID: "e", Path: explicit}, {ID: "m", Path: filepath.Join(t.TempDir(), "missing")}}
	})
	for _, target := range []string{"", scan, explicit} {
		rec, result := listDirectories(t, server.handler, target)
		data, _ := json.Marshal(result)
		var body directoryListResponse
		if rec.Code != http.StatusOK || json.Unmarshal(data, &body) != nil || len(body.Roots) != 3 {
			t.Fatalf("expected exactly three roots, got %d", len(body.Roots))
		}
		for i, path := range []string{browse, scan, explicit} {
			if !sameFilesystemPath(body.Roots[i].Path, canonicalTestPath(t, path)) {
				t.Fatal("wrong canonical root or unstable order")
			}
		}
		if target == "" {
			target = browse
		}
		if !sameFilesystemPath(body.Path, canonicalTestPath(t, target)) {
			t.Fatal("wrong current directory")
		}
	}
	if rec, _ := listDirectories(t, server.handler, filepath.Dir(explicit)); rec.Code != http.StatusForbidden {
		t.Fatal("explicit project must not grant parent access")
	}
}

func TestPickerActivityRejectsUnencodableDates(t *testing.T) {
	home := t.TempDir()
	server := newTestServerWithConfig(t, func(cfg *config.Config) {
		pickerConfig(cfg, home)
		line, _ := json.Marshal(map[string]any{"version": 1, "sessions": map[string]any{"a": map[string]any{"cwd": cfg.Projects[0].Path, "updatedAt": time.Date(10000, 1, 1, 0, 0, 0, 0, time.UTC).Unix()}}})
		writePickerFile(t, filepath.Join(home, "overlay.json"), string(line))
	})
	if readPicker(t, server.handler)["demo"].LastSessionAt != nil {
		t.Fatal("invalid activity must not break JSON encoding")
	}
}
