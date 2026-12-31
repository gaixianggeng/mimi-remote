package httpapi

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"unicode"

	"github.com/gaixianggeng/mimi-remote/internal/config"
)

func resolveListedDirectory(t *testing.T, handler http.Handler, path string) (int, workspaceDescriptor) {
	t.Helper()
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, authedRequest(t, http.MethodPost, "/api/workspaces/resolve", workspaceResolveRequest{Path: path}))
	var result workspaceResolveResponse
	if rec.Code == http.StatusOK {
		if err := json.Unmarshal(rec.Body.Bytes(), &result); err != nil {
			t.Fatal(err)
		}
	}
	return rec.Code, result.Workspace
}

func trimClientWorkspacePath(path string) string {
	return strings.TrimFunc(path, func(r rune) bool {
		return unicode.IsSpace(r) || r == '\u200b'
	})
}

func TestDirectoryListReturnsExactNamesAcrossBrowseAndWorkspaceResolve(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Win32 normalizes trailing spaces")
	}
	browse := t.TempDir()
	server := newTestServerWithConfig(t, func(cfg *config.Config) {
		cfg.BrowseRoots = []string{browse}
	})
	for _, base := range []string{configuredProjectPath(t, server.handler), browse} {
		root, err := filepath.EvalSymlinks(base)
		if err != nil {
			t.Fatal(err)
		}
		names := []string{"sample", "sample ", "sample  ", "sample\u3000", "sample\u200b", "sample \u200b", "\u200b", "only\u200b", "sample\t", "only ", " "}
		markers := map[string]string{}
		for i, name := range names {
			path := filepath.Join(root, name)
			marker := "child-" + string(rune('a'+i))
			if err := os.MkdirAll(filepath.Join(path, marker), 0700); err != nil {
				t.Fatal(err)
			}
			markers[name] = marker
		}
		rec, body := listDirectories(t, server.handler, root)
		if rec.Code != http.StatusOK {
			t.Fatal("cannot enter fixture root")
		}
		entries := body["entries"].([]any)
		if len(entries) != len(names) {
			t.Fatalf("visible entries: %d", len(entries))
		}
		seen := map[string]bool{}
		for _, entry := range entries {
			row := entry.(map[string]any)
			name := row["name"].(string)
			path := row["path"].(string)
			if markers[name] == "" || seen[name] || row["can_browse"] != true {
				t.Fatal("listing lost a name")
			}
			seen[name] = true
			exact := filepath.Join(root, name)
			if filepath.Clean(trimClientWorkspacePath(path)) != exact {
				t.Fatalf("selection changed directory for %q", name)
			}
			rec, inner := listDirectories(t, server.handler, path)
			if rec.Code != http.StatusOK {
				t.Fatalf("listed directory %q not reachable: %d", name, rec.Code)
			}
			children := directoryEntryNames(t, inner)
			if len(children) != 1 || children[0] != markers[name] {
				t.Fatalf("listed directory %q resolved to a different directory", name)
			}
			// The installed client trims the input before opening a browsed workspace.
			openPath := trimClientWorkspacePath(inner["path"].(string))
			if filepath.Clean(openPath) != exact {
				t.Fatalf("client changed identity for %q", name)
			}
			for _, target := range []string{openPath, exact} {
				code, workspace := resolveListedDirectory(t, server.handler, target)
				if code != http.StatusOK || workspace.ID != workspaceIDForRealPath(exact) ||
					filepath.Clean(trimClientWorkspacePath(workspace.Path)) != exact || workspace.Name != name {
					t.Fatalf("workspace identity mismatch for %q", name)
				}
			}
			rec, child := listDirectories(t, server.handler, filepath.Join(exact, markers[name]))
			if rec.Code != http.StatusOK || child["parent_path"] == nil {
				t.Fatalf("no parent for %q", name)
			}
			parent := child["parent_path"].(string)
			if filepath.Clean(trimClientWorkspacePath(parent)) != exact {
				t.Fatalf("client changed parent for %q", name)
			}
			rec, again := listDirectories(t, server.handler, parent)
			if rec.Code != http.StatusOK || filepath.Clean(again["path"].(string)) != exact {
				t.Fatalf("parent changed directory for %q", name)
			}
		}
	}
}

func TestDirectoryListFilePreviewPreservesWhitespaceAndContent(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Win32 normalizes trailing spaces")
	}
	server := newTestServer(t)
	root, err := filepath.EvalSymlinks(configuredProjectPath(t, server.handler))
	if err != nil {
		t.Fatal(err)
	}
	names := []string{"note.txt", "note.txt ", "note.txt\u3000", "note.txt\u200b", "only.txt\t", " "}
	for _, name := range names {
		if err := os.WriteFile(filepath.Join(root, name), []byte("contents:"+name), 0600); err != nil {
			t.Fatal(err)
		}
	}
	rec, listing := listDirectories(t, server.handler, root)
	if rec.Code != http.StatusOK || len(listing["entries"].([]any)) != len(names) {
		t.Fatal("missing file in directory")
	}
	for _, row := range listing["entries"].([]any) {
		file := row.(map[string]any)
		name := file["name"].(string)
		rec, body := readPreviewFile(t, server.handler, file["path"].(string))
		if rec.Code != http.StatusOK || body["path"] != filepath.Join(root, name) || body["name"] != name ||
			body["content_base64"] != base64.StdEncoding.EncodeToString([]byte("contents:"+name)) {
			t.Fatalf("preview did not return the exact listed file %q", name)
		}
	}
	rec, _ = readPreviewFile(t, server.handler, filepath.Join(root, "note.txt  "))
	if rec.Code != http.StatusForbidden || decodeJSON(t, rec)["code"] != fileReadCodeNotFound {
		t.Fatal("missing file must not fall back to trimmed sibling")
	}
}

func TestDirectoryListNeverUsesTrimmedSiblingForInvalidTargets(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Win32 normalizes trailing spaces")
	}
	server := newTestServer(t)
	root := configuredProjectPath(t, server.handler)
	outside := t.TempDir()
	if err := os.Mkdir(filepath.Join(root, "dir"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "file"), []byte("sibling"), 0600); err != nil {
		t.Fatal(err)
	}
	requireTestSymlink(t, outside, filepath.Join(root, "dir "))
	hidden := filepath.Join(outside, "file")
	if err := os.WriteFile(hidden, []byte("private fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	requireTestSymlink(t, hidden, filepath.Join(root, "file "))
	for _, suffix := range []string{" ", "  "} {
		path := filepath.Join(root, "dir"+suffix)
		rec, _ := listDirectories(t, server.handler, path)
		code, _ := resolveListedDirectory(t, server.handler, path)
		if rec.Code != http.StatusForbidden || code != http.StatusForbidden {
			t.Fatal("escaped or missing directory was replaced by a sibling")
		}
	}
	rec, _ := readPreviewFile(t, server.handler, filepath.Join(root, "file "))
	if rec.Code != http.StatusForbidden || decodeJSON(t, rec)["code"] != fileReadCodePathOutsideScope {
		t.Fatal("unauthorized file must not be replaced by a sibling")
	}
}
