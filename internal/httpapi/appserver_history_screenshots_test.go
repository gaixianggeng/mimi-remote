package httpapi

import (
	"bytes"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func screenshotHistoryFixture(t *testing.T, root string) (string, []screenshotKey, [][]byte) {
	t.Helper()
	keys := []screenshotKey{
		{"turn", "first", filepath.Join(root, "old version", "sample.png")},
		{"turn", "second", filepath.Join(root, "new", "sample.png")},
	}
	pictures := [][]byte{testHistoryPNG(t, 10, 10, true), testHistoryPNG(t, 12, 12, false)}
	lines := []string{
		`{"type":"session_meta","payload":{"id":"allowed","cwd":"/repo"}}`,
		`{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"for (const path of paths) image(await tools.view_image({path}))","call_id":"batch","internal_chat_message_metadata_passthrough":{"turn_id":"turn"}}}`,
	}
	for _, key := range keys {
		u := url.URL{Scheme: "file", Path: key.path}
		lines = append(lines, fmt.Sprintf(`{"type":"event_msg","payload":{"type":"item_completed","thread_id":"allowed","turn_id":"turn","item":{"type":"ImageView","id":%q,"path":%q}}}`, key.item, u.String()))
	}
	lines = append(lines, fmt.Sprintf(`{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"batch","internal_chat_message_metadata_passthrough":{"turn_id":"turn"},"output":[{"type":"input_text","text":"ignored"},{"type":"input_image","image_url":"data:image/png;base64,%s"},{"type":"input_image","image_url":"data:image/png;base64,%s"}]}}`, base64.StdEncoding.EncodeToString(pictures[0]), base64.StdEncoding.EncodeToString(pictures[1])))
	return strings.Join(lines, "\n"), keys, pictures
}

func TestHistoryScreenshotGateway(t *testing.T) {
	skipWhereSessionFileGrantsDisabled(t)
	policy, r, root := newSessionFileGrantPolicyForTest(t, "codex")
	home := t.TempDir()
	r.cfg.AppServer.Transport = "local"
	r.cfg.AppServer.SharedCodexHome = home
	history, keys, pictures := screenshotHistoryFixture(t, root)
	path := filepath.Join(home, "sessions", "rollout-allowed.jsonl")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(history), 0600); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite", filepath.Join(home, "state_5.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec("CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT)"); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec("INSERT INTO threads VALUES ('allowed',?)", path); err != nil {
		t.Fatal(err)
	}

	id := json.RawMessage("221")
	if err := policy.reserveHistoryRequest(&id, "thread/turns/list", map[string]any{"threadId": "allowed"}, 128); err != nil {
		t.Fatal(err)
	}
	raw := []byte(fmt.Sprintf(`{"id":221,"result":{"data":[{"id":"turn","items":[{"type":"imageView","id":"second","path":%q},{"type":"imageView","id":"first","path":%q}]}]}}`, keys[1].path, keys[0].path))
	response, forward, failure := policy.observeUpstreamFrame(websocket.TextMessage, raw)
	if !forward || failure != nil || bytes.Contains(response, []byte("base64")) {
		t.Fatal("expected short authorized history response")
	}
	var frame struct {
		Result struct {
			Data []struct {
				Items []struct{ Path, HistoryMediaURL string }
			}
		}
	}
	if err := json.Unmarshal(response, &frame); err != nil {
		t.Fatal(err)
	}
	if len(frame.Result.Data) != 1 || len(frame.Result.Data[0].Items) != 2 {
		t.Fatal("lost image views")
	}
	for i, item := range frame.Result.Data[0].Items {
		id, ok := strings.CutPrefix(item.HistoryMediaURL, appServerHistoryMediaURLPrefix)
		entry, found := r.historyMedia.get(id)
		if !ok || !found || item.Path != keys[1-i].path || !bytes.Equal(entry.data, pictures[1-i]) || !r.sessionFileGrants.granted(item.Path) {
			t.Fatalf("wrong image or missing original fallback for item %d", i)
		}
	}
	pending := appServerGatewayPendingHistoryRequest{method: "thread/turns/list", threadID: "allowed"}
	unchanged := func(reason string) {
		t.Helper()
		got, release := policy.restoreHistoryScreenshots(raw, pending)
		if release != nil || !bytes.Equal(got, raw) {
			t.Fatalf("%s: should leave the history response unchanged", reason)
		}
	}
	pending.threadID = "unknown"
	unchanged("unapproved thread")
	pending.threadID = "allowed"
	r.cfg.AppServer.Transport = "ssh"
	unchanged("remote runtime")
	r.cfg.AppServer.Transport = "local"
	policy.runtimeID = "claude"
	unchanged("unrelated runtime")
	policy.runtimeID = "codex"
	outside := filepath.Join(home, "rollout-allowed.jsonl")
	if err := os.WriteFile(outside, []byte(history), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec("UPDATE threads SET rollout_path=?", outside); err != nil {
		t.Fatal(err)
	}
	unchanged("outside session store")
}

func TestHistoryScreenshotPartialPage(t *testing.T) {
	skipWhereSessionFileGrantsDisabled(t)
	root := t.TempDir()
	history, keys, pics := screenshotHistoryFixture(t, root)
	thread := appServerGatewayAllowedThread{id: "allowed", cwd: "/repo"}
	item := map[string]any{"id": "second", "type": "imageView", "path": keys[1].path}
	turns := []any{map[string]any{"id": "turn", "items": []any{item}}}
	for method, result := range map[string]map[string]any{
		"thread/items/list": {"data": []any{map[string]any{"turnId": "turn", "item": item}}},
		"thread/read":       {"thread": map[string]any{"id": "allowed", "turns": turns}},
		"thread/resume":     {"thread": map[string]any{"id": "allowed", "turns": turns}},
	} {
		targets := historyScreenshotTargets(result, appServerGatewayPendingHistoryRequest{method: method, threadID: "allowed"}, []string{root})
		got := readHistoryScreenshots(strings.NewReader(history), thread, targets)
		if len(got) != 1 || !bytes.Equal(got[keys[1]].data, pics[1]) {
			t.Fatalf("%s: partial page restored the wrong image", method)
		}
	}
}

func TestHistoryScreenshotNativeViewUsesCallID(t *testing.T) {
	skipWhereSessionFileGrantsDisabled(t)
	history, keys, pics := screenshotHistoryFixture(t, t.TempDir())
	lines := strings.Split(history, "\n")
	thread := appServerGatewayAllowedThread{id: "allowed", cwd: "/repo"}
	targets := map[screenshotKey]map[string]any{keys[0]: {}}
	output := fmt.Sprintf(`{"type":"response_item","payload":{"type":"function_call_output","call_id":"first","output":[{"type":"input_image","image_url":"data:image/png;base64,%s"}]}}`, base64.StdEncoding.EncodeToString(pics[0]))
	input := strings.Join([]string{lines[0], lines[2], output}, "\n")
	got := readHistoryScreenshots(strings.NewReader(input), thread, targets)
	if !bytes.Equal(got[keys[0]].data, pics[0]) {
		t.Fatal("native screenshot missing")
	}
	wrong := strings.Replace(input, `"call_id":"first"`, `"call_id":"other"`, 1)
	if len(readHistoryScreenshots(strings.NewReader(wrong), thread, targets)) != 0 {
		t.Fatal("unrelated tool output")
	}
}

func TestHistoryScreenshotSkipsUncertainMatches(t *testing.T) {
	skipWhereSessionFileGrantsDisabled(t)
	history, keys, _ := screenshotHistoryFixture(t, t.TempDir())
	thread := appServerGatewayAllowedThread{id: "allowed", cwd: "/repo"}
	targets := map[screenshotKey]map[string]any{keys[0]: {}}
	for reason, input := range map[string]string{
		"mixed output":     strings.Replace(history, "for (", "image(unrelated); for (", 1),
		"session":          strings.Replace(history, `"allowed"`, `"other"`, 1),
		"project":          strings.Replace(history, "/repo", "/another", 1),
		"item":             strings.Replace(history, `"first"`, `"other"`, 1),
		"path":             strings.Replace(history, "old%20version", "new", 1),
		"turn":             strings.Replace(history, `"turn"`, `"other"`, 1),
		"different output": strings.Replace(history, `"batch"`, `"other"`, 1),
		"wrong count":      strings.Replace(history, `"input_image"`, `"input_text"`, 1),
		"concurrent":       strings.Replace(history, "for (", "Promise.all(", 1),
		"bad data":         strings.Replace(history, "base64,", "base64,!", 1),
	} {
		if len(readHistoryScreenshots(strings.NewReader(input), thread, targets)) != 0 {
			t.Errorf("unexpected history image for %s", reason)
		}
	}
}
