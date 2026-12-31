package httpapi

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

type forkHTMLFixture struct {
	htmlFixture
	root                             string
	parentID, forkID, turnID, itemID string
	imagePath, parentPath, forkPath  string
	imageBody, targetText            string
	historyPhase                     string
	parentLines                      []string
}

func forkJSONLine(t *testing.T, value any) string {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func forkMetaPayload(id, root string) map[string]any {
	return map[string]any{
		"id": id, "cwd": root, "account_scoped": true,
		"creator_user_id": "user-one", "creator_account_id": "account-one",
	}
}

func forkSessionMetaLine(t *testing.T, ordinal int64, payload map[string]any) string {
	return forkJSONLine(t, map[string]any{"type": "session_meta", "ordinal": ordinal, "payload": payload})
}

func forkItemCompletedLine(t *testing.T, ordinal int64, parentID, turnID, itemID, text string) string {
	return forkJSONLine(t, map[string]any{
		"type": "event_msg", "ordinal": ordinal,
		"payload": map[string]any{
			"type": "item_completed", "thread_id": parentID, "turn_id": turnID,
			"item": map[string]any{
				"type": "AgentMessage", "id": itemID, "phase": "final_answer",
				"content": []any{map[string]any{"type": "Text", "text": text}},
			},
		},
	})
}

func forkTaskCompleteLine(t *testing.T, ordinal int64, parentID, turnID, text string) string {
	return forkJSONLine(t, map[string]any{
		"type": "event_msg", "ordinal": ordinal,
		"payload": map[string]any{
			"type": "task_complete", "thread_id": parentID, "turn_id": turnID, "last_agent_message": text,
		},
	})
}

func writeForkThreadsDB(t *testing.T, home string, paths map[string]string) {
	t.Helper()
	database, err := sql.Open("sqlite", filepath.Join(home, "state_5.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer database.Close()
	if _, err := database.Exec("CREATE TABLE IF NOT EXISTS threads(id TEXT PRIMARY KEY, rollout_path TEXT)"); err != nil {
		t.Fatal(err)
	}
	for id, path := range paths {
		if _, err := database.Exec("INSERT OR REPLACE INTO threads(id, rollout_path) VALUES (?, ?)", id, path); err != nil {
			t.Fatal(err)
		}
	}
}

func newForkHTMLFixture(t *testing.T) *forkHTMLFixture {
	t.Helper()
	f := newHTMLFixture(t)
	root, err := filepath.EvalSymlinks(f.router.cfg.Projects[0].Path)
	if err != nil {
		t.Fatal(err)
	}
	x := &forkHTMLFixture{
		htmlFixture:  f,
		root:         root,
		parentID:     "parent-thread",
		forkID:       "fork-thread",
		turnID:       "turn-one",
		itemID:       "item-one",
		imageBody:    "<p>inherited image</p>",
		historyPhase: "final_answer",
	}
	x.imagePath = filepath.Join(f.home, "visualizations", "2026", "12", "22", x.parentID, "fork.html")
	if err := os.MkdirAll(filepath.Dir(x.imagePath), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(x.imagePath, []byte(x.imageBody), 0600); err != nil {
		t.Fatal(err)
	}
	x.targetText = "Inherited answer\n" + htmlMarker(x.imagePath) + "\nDone."
	x.parentLines = x.parentLinesForText(t, x.targetText)
	sessions := filepath.Join(f.home, "sessions")
	if err := os.MkdirAll(sessions, 0700); err != nil {
		t.Fatal(err)
	}
	x.parentPath = filepath.Join(sessions, "rollout-2026-12-22T00-00-00-"+x.parentID+".jsonl")
	x.forkPath = filepath.Join(sessions, "rollout-2026-12-22T00-00-01-"+x.forkID+".jsonl")
	f.policy.allowThread(appServerGatewayAllowedThread{
		id: x.forkID, cwd: root, scopeID: "demo", runtimeID: appServerRuntimeCodexID,
	})
	x.install(t, nil, nil, nil, nil, nil)
	writeForkThreadsDB(t, f.home, map[string]string{x.parentID: x.parentPath, x.forkID: x.forkPath})
	return x
}

func (x *forkHTMLFixture) parentLinesForText(t *testing.T, text string) []string {
	t.Helper()
	return []string{
		forkSessionMetaLine(t, 0, forkMetaPayload(x.parentID, x.root)),
		forkJSONLine(t, map[string]any{
			"type": "response_item", "ordinal": int64(1),
			"payload": map[string]any{"type": "message", "content": strings.Repeat("x", 96<<10)},
		}),
		forkItemCompletedLine(t, 2, x.parentID, x.turnID, x.itemID, text),
		forkTaskCompleteLine(t, 3, x.parentID, x.turnID, text),
		forkJSONLine(t, map[string]any{
			"type": "response_item", "ordinal": int64(4),
			"payload": map[string]any{"type": "message", "content": "tail"},
		}),
	}
}

func (x *forkHTMLFixture) install(
	t *testing.T, parentLines, extraParentLines []string,
	mutateFork func(map[string]any, int64, int64), forkOrdinal, boundary *int64,
) {
	t.Helper()
	if parentLines == nil {
		parentLines = x.parentLines
	}
	prefix := strings.Join(parentLines, "\n") + "\n"
	ordinalCount := int64(len(parentLines))
	baseBytes := int64(len(prefix))
	if boundary != nil {
		baseBytes = *boundary
	}
	topOrdinal := ordinalCount
	if forkOrdinal != nil {
		topOrdinal = *forkOrdinal
	}
	payload := forkMetaPayload(x.forkID, x.root)
	payload["history_mode"] = "paginated"
	payload["forked_from_id"] = x.parentID
	payload["forked_from_ordinal_exclusive"] = ordinalCount
	payload["history_base"] = map[string]any{
		"thread_id": x.parentID, "end_ordinal_exclusive": ordinalCount, "end_byte_offset": baseBytes,
	}
	if mutateFork != nil {
		mutateFork(payload, ordinalCount, baseBytes)
	}
	parentData := prefix
	if len(extraParentLines) > 0 {
		parentData += strings.Join(extraParentLines, "\n") + "\n"
	}
	if err := os.WriteFile(x.parentPath, []byte(parentData), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(x.forkPath, []byte(forkSessionMetaLine(t, topOrdinal, payload)+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
}

func (x *forkHTMLFixture) historyFrame(t *testing.T, method string, id int) ([]byte, []byte) {
	t.Helper()
	item := map[string]any{
		"id": x.itemID, "type": "agentMessage", "text": x.targetText,
	}
	if x.historyPhase != "" {
		item["phase"] = x.historyPhase
	}
	var params, result map[string]any
	switch method {
	case "thread/turns/list":
		params = map[string]any{"threadId": x.forkID, "itemsView": "summary"}
		result = map[string]any{"data": []any{map[string]any{
			"id": x.turnID, "status": "completed", "items": []any{item},
		}}}
	case "thread/items/list":
		params = map[string]any{"threadId": x.forkID, "turnId": x.turnID}
		result = map[string]any{"data": []any{map[string]any{"turnId": x.turnID, "item": item}}}
	default:
		t.Fatalf("unsupported history method %q", method)
	}
	request, _ := json.Marshal(map[string]any{"id": id, "method": method, "params": params})
	response, _ := json.Marshal(map[string]any{"id": id, "result": result})
	return request, response
}

func (x *forkHTMLFixture) projectHistory(t *testing.T, method string, id int) ([]htmlBlock, func(bool)) {
	t.Helper()
	request, response := x.historyFrame(t, method, id)
	if _, err := x.policy.validateClientFrame(websocket.TextMessage, request); err != nil {
		t.Fatalf("%s history request rejected: %s", method, err.message)
	}
	return x.project(t, response)
}

func TestHTMLArtifactForkHistorySummaryAndDetail(t *testing.T) {
	for _, method := range []string{"thread/turns/list", "thread/items/list"} {
		t.Run(method, func(t *testing.T) {
			x := newForkHTMLFixture(t)
			blocks, done := x.projectHistory(t, method, 7)
			if len(blocks) != 1 {
				t.Fatalf("got %d blocks, want 1", len(blocks))
			}
			block := blocks[0]
			if block.ThreadID != x.forkID || block.TurnID != x.turnID || block.ItemID != x.itemID ||
				block.Anchor != 0 || block.Kind != "html" || len(block.ArtifactID) != 32 {
				t.Fatalf("unexpected inherited block: %+v", block)
			}
			if done == nil {
				t.Fatal("missing completion callback for inherited block")
			}
			done(true)
			rec := x.read(t, block.ArtifactID, 200)
			if rec.Body.String() != x.imageBody {
				t.Fatalf("read body = %q, want %q", rec.Body.String(), x.imageBody)
			}
		})
	}
}

func TestHTMLArtifactForkHistoryKeepsMarkerOrdinals(t *testing.T) {
	x := newForkHTMLFixture(t)
	x.targetText = "First\n" + htmlMarker(x.imagePath) + "\nSecond\n" + htmlMarker(x.imagePath) + "\nDone."
	x.install(t, x.parentLinesForText(t, x.targetText), nil, nil, nil, nil)
	blocks, done := x.projectHistory(t, "thread/items/list", 7)
	if len(blocks) != 2 || blocks[0].Anchor != 0 || blocks[1].Anchor != 1 ||
		blocks[0].ArtifactID == blocks[1].ArtifactID || done == nil {
		t.Fatalf("unexpected marker grants: %+v", blocks)
	}
	done(true)
	for _, block := range blocks {
		if rec := x.read(t, block.ArtifactID, 200); rec.Body.String() != x.imageBody {
			t.Fatal("inherited image was not readable")
		}
	}
}

func TestHTMLArtifactForkHistoryRevalidatesSource(t *testing.T) {
	for _, test := range []struct {
		name   string
		mutate func(*testing.T, *forkHTMLFixture)
	}{
		{
			name: "parent line changed",
			mutate: func(t *testing.T, x *forkHTMLFixture) {
				data, err := os.ReadFile(x.parentPath)
				if err != nil {
					t.Fatal(err)
				}
				changed := bytes.Replace(data, []byte("Inherited answer"), []byte("InheriteX answer"), 1)
				if bytes.Equal(data, changed) {
					t.Fatal("fixture target line not found")
				}
				if err := os.WriteFile(x.parentPath, changed, 0600); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "parent replaced",
			mutate: func(t *testing.T, x *forkHTMLFixture) {
				data, err := os.ReadFile(x.parentPath)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.Rename(x.parentPath, x.parentPath+".old"); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(x.parentPath, data, 0600); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "parent removed",
			mutate: func(t *testing.T, x *forkHTMLFixture) {
				if err := os.Remove(x.parentPath); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "child removed",
			mutate: func(t *testing.T, x *forkHTMLFixture) {
				if err := os.Remove(x.forkPath); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "child replaced",
			mutate: func(t *testing.T, x *forkHTMLFixture) {
				data, err := os.ReadFile(x.forkPath)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.Rename(x.forkPath, x.forkPath+".old"); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(x.forkPath, data, 0600); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "child truncated",
			mutate: func(t *testing.T, x *forkHTMLFixture) {
				if err := os.Truncate(x.forkPath, 1); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "lookup path changed",
			mutate: func(t *testing.T, x *forkHTMLFixture) {
				data, err := os.ReadFile(x.parentPath)
				if err != nil {
					t.Fatal(err)
				}
				other := filepath.Join(x.home, "sessions", "rollout-copy-"+x.parentID+".jsonl")
				if err := os.WriteFile(other, data, 0600); err != nil {
					t.Fatal(err)
				}
				writeForkThreadsDB(t, x.home, map[string]string{
					x.parentID: other, x.forkID: x.forkPath,
				})
			},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			x := newForkHTMLFixture(t)
			blocks, done := x.projectHistory(t, "thread/items/list", 7)
			if len(blocks) != 1 || done == nil {
				t.Fatalf("got %d blocks, want 1", len(blocks))
			}
			done(true)
			if rec := x.read(t, blocks[0].ArtifactID, 200); rec.Body.String() != x.imageBody {
				t.Fatal("inherited image was not readable before mutation")
			}
			test.mutate(t, x)
			x.read(t, blocks[0].ArtifactID, 404)
		})
	}
}

func TestHTMLArtifactForkHistoryDoesNotCacheProofAcrossPages(t *testing.T) {
	x := newForkHTMLFixture(t)
	blocks, done := x.projectHistory(t, "thread/turns/list", 7)
	if len(blocks) != 1 || done == nil {
		t.Fatalf("got %d blocks, want 1", len(blocks))
	}
	done(false)
	data, err := os.ReadFile(x.parentPath)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(x.parentPath, bytes.Replace(data,
		[]byte("Inherited answer"), []byte("InheriteX answer"), 1), 0600); err != nil {
		t.Fatal(err)
	}
	again, againDone := x.projectHistory(t, "thread/turns/list", 8)
	if len(again) != 0 || againDone != nil {
		t.Fatal("re-proved a later page from stale rollout evidence")
	}
}

func TestHTMLArtifactForkHistoryRejectsInvalidProof(t *testing.T) {
	for _, test := range []struct {
		name  string
		setup func(*testing.T, *forkHTMLFixture)
	}{
		{
			name: "missing forked_from_id",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.install(t, nil, nil, func(p map[string]any, _, _ int64) { delete(p, "forked_from_id") }, nil, nil)
			},
		},
		{
			name: "missing history_base",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.install(t, nil, nil, func(p map[string]any, _, _ int64) { delete(p, "history_base") }, nil, nil)
			},
		},
		{
			name: "not paginated",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.install(t, nil, nil, func(p map[string]any, _, _ int64) { p["history_mode"] = "full" }, nil, nil)
			},
		},
		{
			name: "child cwd not exact",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.install(t, nil, nil, func(p map[string]any, _, _ int64) { p["cwd"] = x.root + "/." }, nil, nil)
			},
		},
		{
			name: "parent cwd differs",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := slices.Clone(x.parentLines)
				payload := forkMetaPayload(x.parentID, x.root)
				payload["cwd"] = x.root + "/."
				lines[0] = forkSessionMetaLine(t, 0, payload)
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "account mismatch",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.install(t, nil, nil, func(p map[string]any, _, _ int64) {
					p["creator_account_id"] = "account-two"
				}, nil, nil)
			},
		},
		{
			name: "not account scoped",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.install(t, nil, nil, func(p map[string]any, _, _ int64) { p["account_scoped"] = false }, nil, nil)
			},
		},
		{
			name: "ordinal mismatch",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.install(t, nil, nil, func(p map[string]any, n, _ int64) {
					p["forked_from_ordinal_exclusive"] = n - 1
				}, nil, nil)
			},
		},
		{
			name: "boundary splits line",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				prefix := strings.Join(x.parentLines, "\n") + "\n"
				boundary := int64(len(prefix) - 1)
				x.install(t, nil, nil, nil, nil, &boundary)
			},
		},
		{
			name: "oversized boundary",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				boundary := forkBaseMaxBytes + 1
				x.install(t, nil, nil, nil, nil, &boundary)
			},
		},
		{
			name: "parent itself is a fork",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := slices.Clone(x.parentLines)
				payload := forkMetaPayload(x.parentID, x.root)
				payload["forked_from_id"] = "grandparent-thread"
				lines[0] = forkSessionMetaLine(t, 0, payload)
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "target after boundary",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				prefix := []string{
					forkSessionMetaLine(t, 0, forkMetaPayload(x.parentID, x.root)),
					forkJSONLine(t, map[string]any{"type": "response_item", "ordinal": int64(1)}),
					forkJSONLine(t, map[string]any{"type": "response_item", "ordinal": int64(2)}),
				}
				extra := []string{
					forkItemCompletedLine(t, 3, x.parentID, x.turnID, x.itemID, x.targetText),
					forkTaskCompleteLine(t, 4, x.parentID, x.turnID, x.targetText),
				}
				x.install(t, prefix, extra, nil, nil, nil)
			},
		},
		{
			name: "conflicting keys in assistant record",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := slices.Clone(x.parentLines)
				lines[2] = strings.Replace(lines[2], `"phase":"final_answer"`,
					`"phase":"commentary","phase":"final_answer"`, 1)
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "duplicate target",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := []string{
					x.parentLines[0],
					forkItemCompletedLine(t, 1, x.parentID, x.turnID, x.itemID, x.targetText),
					forkItemCompletedLine(t, 2, x.parentID, x.turnID, x.itemID, x.targetText),
					forkTaskCompleteLine(t, 3, x.parentID, x.turnID, x.targetText),
				}
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "task message mismatch",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := slices.Clone(x.parentLines)
				lines[3] = forkTaskCompleteLine(t, 3, x.parentID, x.turnID, x.targetText+" changed")
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "task missing last_agent_message",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := slices.Clone(x.parentLines)
				lines[3] = forkJSONLine(t, map[string]any{
					"type": "event_msg", "ordinal": int64(3),
					"payload": map[string]any{
						"type": "task_complete", "thread_id": x.parentID, "turn_id": x.turnID,
					},
				})
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "task before target",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := []string{
					x.parentLines[0],
					forkTaskCompleteLine(t, 1, x.parentID, x.turnID, x.targetText),
					forkItemCompletedLine(t, 2, x.parentID, x.turnID, x.itemID, x.targetText),
				}
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "task missing",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := []string{
					x.parentLines[0],
					forkItemCompletedLine(t, 1, x.parentID, x.turnID, x.itemID, x.targetText),
				}
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "ambiguous later task",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := []string{
					x.parentLines[0],
					forkItemCompletedLine(t, 1, x.parentID, x.turnID, x.itemID, x.targetText),
					forkTaskCompleteLine(t, 2, x.parentID, x.turnID, x.targetText),
					forkTaskCompleteLine(t, 3, x.parentID, x.turnID, x.targetText),
				}
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "extra task before target",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				lines := []string{
					x.parentLines[0],
					forkTaskCompleteLine(t, 1, x.parentID, x.turnID, x.targetText),
					forkItemCompletedLine(t, 2, x.parentID, x.turnID, x.itemID, x.targetText),
					forkTaskCompleteLine(t, 3, x.parentID, x.turnID, x.targetText),
				}
				x.install(t, lines, nil, nil, nil, nil)
			},
		},
		{
			name: "history phase missing",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.historyPhase = ""
			},
		},
		{
			name: "history phase not final_answer",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.historyPhase = "analysis"
			},
		},
		{
			name: "history text mismatch",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				x.targetText += " edited"
			},
		},
		{
			name: "marker under third thread",
			setup: func(t *testing.T, x *forkHTMLFixture) {
				third := filepath.Join(x.home, "visualizations", "2026", "12", "22", "third-thread", "pic.html")
				x.targetText = "Inherited answer\n" + htmlMarker(third) + "\nDone."
				x.install(t, x.parentLinesForText(t, x.targetText), nil, nil, nil, nil)
			},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			x := newForkHTMLFixture(t)
			test.setup(t, x)
			blocks, done := x.projectHistory(t, "thread/items/list", 7)
			if len(blocks) != 0 || done != nil {
				t.Fatalf("unexpected inherited grant: %+v", blocks)
			}
		})
	}
}

func TestHTMLArtifactForkBusyDoesNotDoProofIO(t *testing.T) {
	x := newForkHTMLFixture(t)
	blocks, done := x.projectHistory(t, "thread/items/list", 7)
	if len(blocks) != 1 || done == nil {
		t.Fatalf("got %d blocks, want 1", len(blocks))
	}
	done(true)
	if err := os.Remove(x.parentPath); err != nil {
		t.Fatal(err)
	}
	registry := &x.router.artifacts
	registry.mu.Lock()
	registry.reads = htmlMaxConcurrentReads
	registry.mu.Unlock()
	if rec := x.read(t, blocks[0].ArtifactID, http.StatusTooManyRequests); rec.Header().Get("Retry-After") != "1" {
		t.Fatal("missing bounded retry hint without proof IO")
	}
	registry.mu.Lock()
	registry.reads = 0
	registry.mu.Unlock()
	x.read(t, blocks[0].ArtifactID, http.StatusNotFound)
}

func TestHTMLArtifactForkLiveFrameDoesNotGrant(t *testing.T) {
	x := newForkHTMLFixture(t)
	payload, _ := json.Marshal(map[string]any{
		"method": "item/completed",
		"params": map[string]any{
			"threadId": x.forkID, "turnId": x.turnID,
			"item": map[string]any{
				"id": x.itemID, "type": "agentMessage", "phase": "final_answer", "text": x.targetText,
			},
		},
	})
	blocks, done := x.project(t, payload)
	if len(blocks) != 0 || done != nil {
		t.Fatalf("unexpected live grant: %+v", blocks)
	}
}
