package httpapi

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestThreadListSearchForwardingByRuntime(t *testing.T) {
	request := []byte(`{"id":1,"method":"thread/list","params":{"searchTerm":"Desktop","sortKey":"updated_at","sortDirection":"desc","archived":false,"limit":10,"useStateDbOnly":false}}`)
	for _, runtimeID := range []string{"agy", "claude", "codex"} {
		t.Run(runtimeID, func(t *testing.T) {
			policy, _, _ := newThreadSearchPolicy(t)
			policy.runtimeID = runtimeID
			frame, err := policy.validateClientFrame(websocket.TextMessage, request)
			if err != nil {
				t.Fatal(err.message)
			}
			params := decodeGatewayParamsForTest(t, frame)
			id := json.RawMessage("1")
			pending := policy.pendingThreads[gatewayRequestIDKey(&id)]
			wantTerm, wantLimit := "", int64(10)
			switch runtimeID {
			case "agy":
				wantLimit = appServerGatewayThreadListMaxLimit
				if pending.agySearch == nil || pending.agySearch.term != "desktop" || pending.responseLimit != 10 {
					t.Fatalf("Antigravity search was not registered for gateway filtering: %+v", pending)
				}
				if _, err := policy.validateClientFrame(websocket.TextMessage, []byte(`{"id":2,"method":"thread/list","params":{"searchTerm":"Desktop"}}`)); err != nil {
					t.Fatal(err.message)
				}
				defaultID := json.RawMessage("2")
				if pending := policy.pendingThreads[gatewayRequestIDKey(&defaultID)]; pending.responseLimit != 25 {
					t.Fatalf("Antigravity search changed the default client page size: %d", pending.responseLimit)
				}
			case "claude":
				wantTerm = "Desktop"
			}
			if term, exists := params["searchTerm"]; (wantTerm != "" && term != wantTerm) || (wantTerm == "" && exists) {
				t.Fatalf("unexpected forwarded search term: %v", params)
			}
			if params["sortKey"] != "updated_at" || params["sortDirection"] != "desc" || params["archived"] != false ||
				gatewayOptionalInt64Param(params, "limit") != wantLimit {
				t.Fatalf("unexpected thread/list filters or upstream limit: %v", params)
			}
		})
	}
	for _, runtimeID := range []string{appServerRuntimeAgyID, appServerRuntimeClaudeID} {
		t.Run(runtimeID+"/adapter trim validation", func(t *testing.T) {
			policy, projectDir, _ := newThreadSearchPolicy(t)
			policy.runtimeID = runtimeID
			maxTerm := strings.Repeat("a", appServerGatewayThreadSearchTermMaxBytes)
			for index, tc := range []struct{ term, wantError string }{
				{term: "\ufeff", wantError: "非空字符串"},
				{term: "\u0085"},
				{term: "\ufeff" + maxTerm + "\ufeff"},
				{term: "\u0085" + maxTerm, wantError: "不能超过"},
			} {
				frame, err := submitThreadListSearch(t, policy, index+1, map[string]any{"cwd": projectDir, "searchTerm": tc.term})
				if tc.wantError != "" {
					if err == nil || !strings.Contains(err.message, tc.wantError) {
						t.Fatalf("search term %q should be rejected with %q: %+v", tc.term, tc.wantError, err)
					}
					continue
				}
				if err != nil || decodeGatewayParamsForTest(t, frame)["searchTerm"] != tc.term {
					t.Fatalf("search term %q should be forwarded unchanged: %s, %+v", tc.term, frame, err)
				}
				if runtimeID == appServerRuntimeAgyID && policy.pendingThreads[fmt.Sprint(index+1)].agySearch == nil {
					t.Fatalf("search term %q bypassed the Agy search transaction", tc.term)
				}
			}
		})
	}

	for _, tc := range []struct {
		name       string
		cwd        func(string, string, string) any
		wantSearch bool
		wantError  bool
	}{
		{name: "null", cwd: func(string, string, string) any { return nil }, wantSearch: true},
		{name: "directory", cwd: func(dir, _, _ string) any { return dir }},
		{name: "directory array", cwd: func(dir, browse, _ string) any { return []string{dir, browse} }},
		{name: "mixed authorization", cwd: func(dir, _, outside string) any { return []string{dir, outside} }, wantError: true},
		{name: "wrong type", cwd: func(string, string, string) any { return true }, wantError: true},
		{name: "blank directory", cwd: func(string, string, string) any { return " " }, wantError: true},
		{name: "empty array", cwd: func(string, string, string) any { return []string{} }, wantError: true},
		{name: "invalid array", cwd: func(dir, _, _ string) any { return []any{dir, 42} }, wantError: true},
	} {
		t.Run("agy/"+tc.name, func(t *testing.T) {
			policy, projectDir, browseDir := newThreadSearchPolicy(t)
			policy.runtimeID = appServerRuntimeAgyID
			cwd := tc.cwd(projectDir, browseDir, t.TempDir())
			frame, policyErr := submitThreadListSearch(t, policy, 1, map[string]any{
				"cwd": cwd, "limit": 10, "searchTerm": " Desktop ",
			})
			if tc.wantError {
				if policyErr == nil || len(policy.pendingThreads) != 0 {
					t.Fatalf("invalid cwd was admitted: %s, %+v", frame, policyErr)
				}
				return
			}
			if policyErr != nil {
				t.Fatal(policyErr.message)
			}
			params := decodeGatewayParamsForTest(t, frame)
			pending := policy.pendingThreads["1"]
			if tc.wantSearch {
				if pending.agySearch == nil || params["cwd"] != nil || params["searchTerm"] != nil ||
					gatewayOptionalInt64Param(params, "limit") != appServerGatewayThreadListMaxLimit {
					t.Fatalf("expected gateway search with the internal page size: %v", params)
				}
				return
			}
			wantCWD, _ := json.Marshal(cwd)
			gotCWD, _ := json.Marshal(params["cwd"])
			if pending.agySearch == nil || pending.globalDiscovery || !bytes.Equal(gotCWD, wantCWD) ||
				params["searchTerm"] != " Desktop " || gatewayOptionalInt64Param(params, "limit") != 10 {
				t.Fatalf("directory search changed scope or filters: %v", params)
			}
		})
	}

	t.Run("agy/scoped list without search", func(t *testing.T) {
		policy, projectDir, browseDir := newThreadSearchPolicy(t)
		policy.runtimeID = appServerRuntimeAgyID
		runGitTestCommand(t, projectDir, "init")
		runGitTestCommand(t, projectDir, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-m", "initial")
		siblingDir := filepath.Join(browseDir, "sibling")
		runGitTestCommand(t, projectDir, "worktree", "add", "--detach", siblingDir, "HEAD")
		root := agySearchTestRow("root", projectDir, 30)
		sibling := agySearchTestRow("sibling", siblingDir, 29)
		sibling["canAcceptDirectInput"] = true
		params := map[string]any{"cwd": projectDir, "searchTerm": "needle", "limit": 2, "sortKey": "updated_at"}
		if _, err := submitThreadListSearch(t, policy, 1, params); err != nil {
			t.Fatal(err.message)
		}
		assertAgySearchPage(t, observeAgySearchPage(t, policy, 1, nil, nil, root, sibling), "root")
		readSibling := func() *appServerGatewayPolicyError {
			_, err := policy.validateClientFrame(websocket.TextMessage, []byte(`{"id":4,"method":"thread/read","params":{"threadId":"sibling"}}`))
			return err
		}
		if err := readSibling(); err == nil {
			t.Fatal("directory keyword search authorized a sibling worktree")
		}

		delete(params, "searchTerm")
		if _, err := submitThreadListSearch(t, policy, 2, params); err != nil {
			t.Fatal(err.message)
		}
		page := assertAgySearchPage(t, observeAgySearchPage(t, policy, 2, "adapter-next", nil, root, sibling), "root", "sibling")
		if page.NextCursor != "adapter-next" {
			t.Fatalf("scoped list changed the adapter cursor: %q", page.NextCursor)
		}
		budgetKey := gatewayHistoryBudgetKey(projectDir, "thread/list", "list")
		requests := policy.historyBudgets[budgetKey].requests
		params["cursor"] = page.NextCursor
		forwarded, err := submitThreadListSearch(t, policy, 3, params)
		if err != nil {
			t.Fatal(err.message)
		}
		if decodeGatewayParamsForTest(t, forwarded)["cursor"] != "adapter-next" || requests == 0 ||
			policy.historyBudgets[budgetKey].requests != requests {
			t.Fatal("scoped continuation must forward the adapter cursor without spending a request credit")
		}
		assertAgySearchPage(t, observeAgySearchPage(t, policy, 3, nil, nil, sibling), "sibling")
		if err := readSibling(); err != nil {
			t.Fatal(err.message)
		}
		if thread, ok := policy.allowedThread("sibling"); !ok || !thread.readOnly || thread.canAcceptDirectInput {
			t.Fatalf("scoped list did not grant read-only access to the sibling: %+v", thread)
		}
	})
}

func TestAgyGlobalListSearchAuthorizedPagination(t *testing.T) {
	t.Run("explicit directories", testAgyScopedListSearchAuthorizedPagination)
	t.Run("Unicode matching", func(t *testing.T) {
		for _, tc := range []struct {
			term    string
			wantIDs []string
		}{
			{term: "ος", wantIDs: []string{"unicode-title"}},
			{term: "ΟΣ", wantIDs: []string{"unicode-title"}},
			{term: "οσ"},
			{term: "İzin", wantIDs: []string{"unicode-title"}},
			{term: "izin", wantIDs: []string{"ascii-title"}},
			{term: "\ufeffNeedle\ufeff", wantIDs: []string{"ascii-title", "nel-title"}},
			{term: "\u0085Needle\u0085", wantIDs: []string{"nel-title"}},
		} {
			t.Run(tc.term, func(t *testing.T) {
				policy, projectDir, _ := newThreadSearchPolicy(t)
				policy.runtimeID = appServerRuntimeAgyID
				unicodeTitle := agySearchTestRow("unicode-title", projectDir, 10)
				unicodeTitle["name"] = "ΟΣ İzin"
				asciiTitle := agySearchTestRow("ascii-title", projectDir, 9)
				asciiTitle["name"] = "izin Needle"
				nelTitle := agySearchTestRow("nel-title", projectDir, 8)
				nelTitle["name"] = "\u0085Needle\u0085"
				if _, err := submitThreadListSearch(t, policy, 1, map[string]any{"searchTerm": tc.term}); err != nil {
					t.Fatal(err.message)
				}
				page := assertAgySearchPage(t, observeAgySearchPage(t, policy, 1, nil, nil, unicodeTitle, asciiTitle, nelTitle), tc.wantIDs...)
				if page.NextCursor != "" {
					t.Fatal("terminal Unicode search returned a forward cursor")
				}
			})
		}
	})
	t.Run("explicit directory Unicode cursor", func(t *testing.T) {
		for _, tc := range []struct{ term, equivalent, different, title string }{
			{term: "ΟΣ", equivalent: "ος", different: "οσ", title: "ΟΣ"},
			{term: "İzin", equivalent: "i\u0307zin", different: "izin", title: "İzin"},
			{term: "\ufeffNeedle\ufeff", equivalent: "needle", different: "\u0085needle", title: "Needle"},
			{term: "\u0085Needle\u0085", equivalent: "\ufeff\u0085needle\u0085\ufeff", different: "needle", title: "\u0085Needle\u0085"},
		} {
			t.Run(tc.term, func(t *testing.T) {
				policy, projectDir, _ := newThreadSearchPolicy(t)
				policy.runtimeID = appServerRuntimeAgyID
				params := map[string]any{"cwd": projectDir, "searchTerm": tc.term, "limit": 1, "sortKey": "updated_at"}
				frame, err := submitThreadListSearch(t, policy, 1, params)
				if err != nil {
					t.Fatal(err.message)
				}
				forwarded := decodeGatewayParamsForTest(t, frame)
				if forwarded["searchTerm"] != tc.term || forwarded["cwd"] == nil {
					t.Fatalf("directory search did not delegate matching to the adapter: %v", forwarded)
				}
				first := agySearchTestRow("first", projectDir, 10)
				extra := agySearchTestRow("extra", projectDir, 9)
				first["name"], extra["name"] = tc.title, tc.title
				page := assertAgySearchPage(t, observeAgySearchPage(t, policy, 1, nil, nil, first, extra), "first")
				if page.NextCursor == "" {
					t.Fatal("missing forward cursor")
				}
				params["cursor"], params["searchTerm"] = page.NextCursor, tc.different
				if _, err := submitThreadListSearch(t, policy, 2, params); err == nil || !strings.Contains(err.message, "cursor") {
					t.Fatalf("different search term %q reused the cursor: %+v", tc.different, err)
				}
				params["searchTerm"] = tc.equivalent
				if _, err := submitThreadListSearch(t, policy, 3, params); err != nil {
					t.Fatalf("equivalent search term %q rejected the cursor: %s", tc.equivalent, err.message)
				}
				assertAgySearchPage(t, observeAgySearchPage(t, policy, 3, nil, nil, extra), "extra")
			})
		}
	})
	for _, extraHit := range []bool{false, true} {
		for _, privateMatches := range []bool{false, true} {
			t.Run(fmt.Sprintf("extra_hit_%t/private_text_matches_%t", extraHit, privateMatches), func(t *testing.T) {
				policy, projectDir, _ := newThreadSearchPolicy(t)
				policy.runtimeID = appServerRuntimeAgyID
				outside := t.TempDir()
				type row struct {
					ID                   string `json:"id"`
					CWD                  string `json:"cwd"`
					Name                 string `json:"name"`
					Preview              string `json:"preview"`
					UpdatedAt            int    `json:"updatedAt"`
					CanAcceptDirectInput bool   `json:"canAcceptDirectInput"`
				}
				rows := make([]row, 155)
				for index := range rows {
					rows[index] = row{ID: fmt.Sprintf("private-%03d", index), CWD: outside, UpdatedAt: len(rows) - index}
					if privateMatches {
						rows[index].Name = "Private NEEDLE title"
						rows[index].Preview = "Private needle preview"
					}
				}
				rows[40] = row{ID: "unmatched", CWD: projectDir, Name: "Unrelated title", Preview: "Unrelated preview", UpdatedAt: rows[40].UpdatedAt}
				rows[50].ID, rows[50].CWD, rows[50].Name, rows[50].Preview = "title", projectDir, "Unique Visible NEEDLE", ""
				rows[50].CanAcceptDirectInput = true
				rows[100].ID, rows[100].CWD, rows[100].Name, rows[100].Preview = "preview", projectDir, "", "Visible Needle"
				if extraHit {
					rows[101].ID, rows[101].CWD, rows[101].Name, rows[101].Preview = "extra", projectDir, "", "Another needle"
				}
				cursorForRow := func(item row) string {
					return base64.RawURLEncoding.EncodeToString([]byte(fmt.Sprintf(`{"v":%d,"id":%q}`, item.UpdatedAt, item.ID)))
				}

				upstream, adapter := net.Pipe()
				defer upstream.Close()
				defer adapter.Close()
				adapterErrors := make(chan error, 1)
				go func() {
					doList := func() error {
						defer adapter.Close()
						read := bufio.NewReader(adapter)
						write := json.NewEncoder(adapter)
						for {
							var req struct {
								ID     json.RawMessage `json:"id"`
								Method string          `json:"method"`
								Params map[string]any  `json:"params"`
							}
							line, err := read.ReadBytes('\n')
							if err != nil {
								return err
							}
							dec := json.NewDecoder(bytes.NewReader(line))
							dec.UseNumber()
							if err := dec.Decode(&req); err != nil {
								return err
							}
							if _, exists := req.Params["searchTerm"]; exists || req.Method != "thread/list" {
								return fmt.Errorf("expected unfiltered adapter list, got %+v", req)
							}
							limit := int(gatewayOptionalInt64Param(req.Params, "limit"))
							if limit != appServerGatewayThreadListMaxLimit || req.Params["sortKey"] != "updated_at" {
								return fmt.Errorf("unexpected internal list parameters: %v", req.Params)
							}
							start := 0
							if cursor, _ := gatewayStringParam(req.Params, "cursor"); cursor != "" {
								index := slices.IndexFunc(rows, func(item row) bool { return cursorForRow(item) == cursor })
								if index < 0 {
									return fmt.Errorf("unknown adapter cursor %q", cursor)
								}
								start = index + 1
							}
							if start == 100 {
								// 补页期间收到更新的禁写证据，已缓存的第一页命中不能解除它。
								policy.router.allowGatewayThread(appServerGatewayAllowedThread{
									id: "title", runtimeID: appServerRuntimeAgyID, cwd: canonicalPathBestEffort(projectDir), scopeID: "demo",
									directInputKnown: true, rawDirectInput: rawDirectInputDeny,
								})
							}
							end := min(start+limit, len(rows))
							var next any
							if end < len(rows) {
								next = cursorForRow(rows[end-1])
							}
							if err := write.Encode(map[string]any{"id": req.ID, "result": map[string]any{
								"data": rows[start:end], "nextCursor": next,
							}}); err != nil {
								return err
							}
						}
					}
					adapterErrors <- doList()
				}()

				server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
					upgrader := websocket.Upgrader{}
					serverConn, err := upgrader.Upgrade(w, req, nil)
					if err != nil {
						return
					}
					defer serverConn.Close()
					defer upstream.Close()
					var clientWriteMu, upstreamWriteMu sync.Mutex
					go func() {
						_ = copyClientFramesToClaudeBridge(serverConn, upstream, &clientWriteMu, &upstreamWriteMu, policy, nil)
						_ = upstream.Close()
					}()
					copyClaudeBridgeFrames(context.Background(), bufio.NewReader(upstream), serverConn, &clientWriteMu, policy, nil, nil, "", 0, func(payload []byte) error {
						return writeStdioBridgeCompactedFrame(upstream, &upstreamWriteMu, payload)
					})
				}))
				defer server.Close()
				client, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(server.URL, "http"), nil)
				if err != nil {
					t.Fatal(err)
				}
				defer client.Close()
				_ = client.SetReadDeadline(time.Now().Add(5 * time.Second))

				var requestID int
				page := func(term, cursor string, wantIDs []string, wantNext bool) string {
					t.Helper()
					requestID++
					params := map[string]any{"searchTerm": term, "limit": 2, "sortKey": "updated_at"}
					if cursor != "" {
						params["cursor"] = cursor
					}
					if err := client.WriteJSON(map[string]any{"id": requestID, "method": "thread/list", "params": params}); err != nil {
						t.Fatal(err)
					}
					var response struct {
						ID     int             `json:"id"`
						Error  json.RawMessage `json:"error"`
						Result struct {
							Data       []row  `json:"data"`
							NextCursor string `json:"nextCursor"`
						} `json:"result"`
					}
					if err := client.ReadJSON(&response); err != nil {
						select {
						case adapterErr := <-adapterErrors:
							t.Fatalf("read search response: %v (adapter: %v)", err, adapterErr)
						default:
							t.Fatal(err)
						}
					}
					gotIDs := make([]string, 0, len(response.Result.Data))
					for _, item := range response.Result.Data {
						gotIDs = append(gotIDs, item.ID)
						if item.ID == "title" && item.CanAcceptDirectInput {
							t.Fatal("search restored a revoked direct-input permission")
						}
					}
					next := response.Result.NextCursor
					if response.ID != requestID || response.Error != nil || !slices.Equal(gotIDs, wantIDs) || (next != "") != wantNext {
						t.Fatalf("response ID=%d error=%s ids=%v next=%t, want ids=%v next=%t", response.ID, response.Error, gotIDs, next != "", wantIDs, wantNext)
					}
					return next
				}

				next := page(" needle ", "", []string{"title", "preview"}, extraHit)
				if extraHit {
					if !strings.HasPrefix(next, "mimi_") {
						t.Fatalf("gateway did not issue an opaque cursor: %q", next)
					}
					otherPolicy, _, _ := newThreadSearchPolicy(t)
					otherPolicy.runtimeID = appServerRuntimeAgyID
					differentConnection := fmt.Sprintf(`{"id":1,"method":"thread/list","params":{"searchTerm":"needle","sortKey":"updated_at","cursor":%q}}`, next)
					if _, err := otherPolicy.validateClientFrame(websocket.TextMessage, []byte(differentConnection)); err == nil {
						t.Fatal("search cursor was accepted on another connection")
					}
					differentQuery := fmt.Sprintf(`{"id":99,"method":"thread/list","params":{"searchTerm":"another","sortKey":"updated_at","cursor":%q}}`, next)
					if err := client.WriteMessage(websocket.TextMessage, []byte(differentQuery)); err != nil {
						t.Fatal(err)
					}
					var rejected struct {
						Error json.RawMessage `json:"error"`
					}
					if err := client.ReadJSON(&rejected); err != nil || len(rejected.Error) == 0 {
						t.Fatalf("search cursor was accepted for another query: %+v %v", rejected, err)
					}
					page("NEEDLE", next, []string{"extra"}, false)
				}
				page("unique", "", []string{"title"}, false)
				page("no matching text", "", nil, false)
			})
		}
	}
	t.Run("retry restarts the client page", testAgyGlobalListSearchSamePageRetry)
	t.Run("desktop degradation preserves CLI matches", func(t *testing.T) {
		policy, projectDir, _ := newThreadSearchPolicy(t)
		policy.runtimeID = appServerRuntimeAgyID
		startAgySearchPage(t, policy, 1, "")
		degraded := map[string]any{"schemaVersion": 1, "complete": false,
			"degradedReason": "other_probe_permission_denied", "degradedSources": []string{"other"}}
		first := observeAgySearchPage(t, policy, 1, "internal-2", degraded,
			agySearchTestRow("cli-first", projectDir, 10))
		if len(first.upstreamRequest) == 0 || first.forward || first.policyErr != nil {
			t.Fatalf("expected an internal page for more CLI matches: %+v", first)
		}
		complete := map[string]any{"schemaVersion": 1, "complete": true, "sources": []string{"cli", "other"}}
		last := observeAgySearchPage(t, policy, 1, nil, complete,
			agySearchTestRow("cli-second", projectDir, 9))
		result := assertAgySearchPage(t, last, "cli-first", "cli-second")
		sources, _ := result.ListMeta["degradedSources"].([]any)
		if result.NextCursor != "" || result.ListMeta["complete"] != false ||
			result.ListMeta["degradedReason"] != "other_probe_permission_denied" ||
			!slices.Equal(sources, []any{"other"}) ||
			result.ListMeta["pageDisposition"] != "advance" {
			t.Fatalf("earlier degradation did not survive internal pagination: %+v", result)
		}
	})
}

func testAgyScopedListSearchAuthorizedPagination(t *testing.T) {
	policy, projectDir, browseDir := newThreadSearchPolicy(t)
	policy.runtimeID = appServerRuntimeAgyID
	runGitTestCommand(t, projectDir, "init")
	matchedDir := filepath.Join(projectDir, "requested")
	sameRepoDir := filepath.Join(projectDir, "sibling")
	for _, dir := range []string{matchedDir, sameRepoDir} {
		if err := os.Mkdir(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	params := map[string]any{"cwd": []string{matchedDir, browseDir}, "searchTerm": "needle", "limit": 2, "sortKey": "updated_at"}
	if _, err := submitThreadListSearch(t, policy, 1, params); err != nil {
		t.Fatal(err.message)
	}
	first := agySearchTestRow("first", matchedDir, 29)
	second := agySearchTestRow("second", browseDir, 28)
	extra := agySearchTestRow("extra", matchedDir, 27)
	outOfScope := agySearchTestRow("same-repo", sameRepoDir, 30)
	internal := observeAgySearchPage(t, policy, 1, "internal-2", nil, outOfScope, first)
	if len(internal.upstreamRequest) == 0 || internal.forward || internal.policyErr != nil {
		t.Fatalf("expected scoped list to fill from next upstream page: %+v", internal)
	}
	forwarded := decodeGatewayParamsForTest(t, internal.upstreamRequest)
	if forwarded["cursor"] != "internal-2" || forwarded["searchTerm"] != "needle" ||
		!slices.Equal(forwarded["cwd"].([]any), []any{matchedDir, browseDir}) {
		t.Fatalf("next page changed the authorized adapter filters: %v", forwarded)
	}
	policy.globalListCursors = make(map[string]gatewayGlobalListCursor)
	for index := 0; index < appServerGatewayGlobalCursorMax-1; index++ {
		policy.globalListCursors[fmt.Sprint(index)] = gatewayGlobalListCursor{upstream: "old"}
	}
	page := assertAgySearchPage(t, observeAgySearchPage(t, policy, 1, nil, nil, second, extra), "first", "second")
	assertCursor := func(token, wantID string, inclusive bool) {
		t.Helper()
		if !strings.HasPrefix(token, "mimi_") {
			t.Fatalf("invalid gateway token: %q", token)
		}
		encoded, err := base64.RawURLEncoding.DecodeString(policy.globalListCursors[token].upstream)
		var key struct {
			ID   string
			Incl bool
		}
		if err != nil || json.Unmarshal(encoded, &key) != nil || key.ID != wantID || key.Incl != inclusive {
			t.Fatalf("cursor %q must refer to authorized row %s: %s", token, wantID, encoded)
		}
	}
	assertCursor(page.NextCursor, "second", false)
	assertCursor(page.BackwardsCursor, "first", true)
	backwards := page.BackwardsCursor
	reverse := maps.Clone(params)
	reverse["cursor"] = backwards
	if _, err := submitThreadListSearch(t, policy, 99, reverse); err == nil {
		t.Fatal("backwards cursor was accepted in the original direction")
	}
	reverse["sortDirection"] = "asc"
	for field, value := range map[string]string{"searchTerm": "another", "cwd": matchedDir} {
		otherQuery := maps.Clone(reverse)
		otherQuery[field] = value
		if _, err := submitThreadListSearch(t, policy, 99, otherQuery); err == nil {
			t.Fatalf("backwards cursor was accepted with a changed %s", field)
		}
	}
	otherPolicy, _, _ := newThreadSearchPolicy(t)
	otherPolicy.runtimeID = appServerRuntimeAgyID
	otherPolicy.router = policy.router // 两条连接共享同一授权目录，游标仍只属于签发它的连接。
	if _, err := submitThreadListSearch(t, otherPolicy, 99, reverse); err == nil {
		t.Fatal("backwards cursor was accepted on another connection")
	}
	plainScoped := map[string]any{"cwd": matchedDir, "cursor": backwards, "sortKey": "updated_at"}
	if _, err := submitThreadListSearch(t, policy, 99, plainScoped); err == nil {
		t.Fatal("backwards cursor was accepted by a plain scoped list")
	}
	reversed, err := submitThreadListSearch(t, policy, 4, reverse)
	if err != nil {
		t.Fatal(err.message)
	}
	if forwarded := decodeGatewayParamsForTest(t, reversed); forwarded["sortDirection"] != "asc" ||
		forwarded["cursor"] != policy.globalListCursors[backwards].upstream {
		t.Fatalf("reverse list lost its inclusive anchor: %v", forwarded)
	}
	reversePage := assertAgySearchPage(t, observeAgySearchPage(t, policy, 4, nil, nil, first, outOfScope), "first")
	assertCursor(reversePage.BackwardsCursor, "first", true)
	descending := maps.Clone(params)
	descending["cursor"] = reversePage.BackwardsCursor
	if _, err := submitThreadListSearch(t, policy, 5, descending); err != nil {
		t.Fatalf("backwards cursor from ascending page must allow the default descending direction: %s", err.message)
	}
	assertAgySearchPage(t, observeAgySearchPage(t, policy, 5, nil, nil, first, second), "first", "second")

	if _, ok := policy.allowedThread("extra"); ok {
		t.Fatal("lookahead row was authorized before being returned")
	}
	params["cursor"] = page.NextCursor
	params["sortDirection"] = "asc"
	if _, err := submitThreadListSearch(t, policy, 99, params); err == nil || !strings.Contains(err.message, "cursor") {
		t.Fatalf("ascending list accepted the descending forward cursor: %+v", err)
	}
	params["sortDirection"] = "desc"
	budgetKey := gatewayHistoryBudgetKey("thread-list-global", "thread/list", "list")
	requests := policy.historyBudgets[budgetKey].requests
	forwardedPage, err := submitThreadListSearch(t, policy, 2, params)
	if err != nil {
		t.Fatal(err.message)
	}
	if forwarded := decodeGatewayParamsForTest(t, forwardedPage); forwarded["sortDirection"] != "desc" ||
		forwarded["cursor"] != policy.globalListCursors[page.NextCursor].upstream {
		t.Fatalf("explicit desc continuation lost its forward anchor: %v", forwarded)
	}
	if got := policy.historyBudgets[budgetKey].requests; requests == 0 || got != requests {
		t.Fatalf("explicit desc continuation changed request count from %d to %d", requests, got)
	}
	page = assertAgySearchPage(t, observeAgySearchPage(t, policy, 2, nil, nil, extra, outOfScope), "extra")
	if page.NextCursor != "" {
		t.Fatal("single terminal match produced a forward cursor")
	}
	assertCursor(page.BackwardsCursor, "extra", true)
	delete(params, "cursor")
	params["cwd"] = matchedDir
	if _, err := submitThreadListSearch(t, policy, 3, params); err != nil {
		t.Fatal(err.message)
	}
	page = assertAgySearchPage(t, observeAgySearchPage(t, policy, 3, nil, nil, outOfScope))
	if page.NextCursor != "" || page.BackwardsCursor != "" {
		t.Fatalf("zero authorized matches exposed cursors: %+v", page)
	}
}

func testAgyGlobalListSearchSamePageRetry(t *testing.T) {
	policy, projectDir, browseDir := newThreadSearchPolicy(t)
	policy.runtimeID = appServerRuntimeAgyID
	projectDir, browseDir = canonicalPathBestEffort(projectDir), canonicalPathBestEffort(browseDir)
	for _, dir := range []string{projectDir, browseDir} {
		if err := os.Mkdir(filepath.Join(dir, ".git"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	commonDir := filepath.Join(projectDir, ".git")
	cache := &policy.router.gatewayGitOwnership
	cache.entries = map[string]gatewayGitOwnershipEntry{
		projectDir: {marker: gitOwnershipMarker(projectDir), commonDir: commonDir, ok: true, checkedAt: time.Now()},
	}
	browseMarker := gitOwnershipMarker(browseDir)
	flightKey := browseDir + "\x00" + browseMarker
	cache.inflight = map[string]*gatewayGitOwnershipFlight{flightKey: {done: make(chan struct{})}}

	startAgySearchPage(t, policy, 1, "")
	head := agySearchTestRow("first-of-retry-page", projectDir, 18)
	pending := agySearchTestRow("git-unsettled", browseDir, 17)
	first := assertAgySearchPage(t, observeAgySearchPage(t, policy, 1, nil, nil,
		agySearchTestRow("previous-1", projectDir, 20), agySearchTestRow("previous-2", projectDir, 19), head),
		"previous-1", "previous-2")
	if first.NextCursor == "" {
		t.Fatal("previous page did not issue an advance cursor")
	}
	clientPageStart := startAgySearchPage(t, policy, 2, first.NextCursor)

	intermediate := observeAgySearchPage(t, policy, 2, "internal-2", nil, head)
	if len(intermediate.upstreamRequest) == 0 || intermediate.forward || intermediate.policyErr != nil {
		t.Fatalf("expected internal next page before Git ownership check: %+v", intermediate)
	}
	retry := assertAgySearchPage(t, observeAgySearchPage(t, policy, 2, nil, nil, pending), "first-of-retry-page")
	if retry.NextCursor == "" || retry.ListMeta["pageDisposition"] != "same_page_retry" ||
		retry.ListMeta["retryReason"] != "git_ownership_pending" {
		t.Fatalf("missing same-page retry for unresolved Git ownership: %+v", retry)
	}
	if _, err := submitThreadListSearch(t, policy, 3, map[string]any{
		"searchTerm": "needle", "sortKey": "updated_at", "cursor": retry.NextCursor, "sourceKinds": []string{"vscode"},
	}); err == nil {
		t.Fatal("retry cursor was accepted for a different query")
	}
	budgetKey := gatewayHistoryBudgetKey("thread-list-global", "thread/list", "list")
	if got := policy.historyBudgets[budgetKey].requests; got != 1 {
		t.Fatalf("advance or internal page consumed a request credit: %d", got)
	}

	delete(cache.inflight, flightKey)
	cache.entries[browseDir] = gatewayGitOwnershipEntry{
		marker: browseMarker, commonDir: commonDir, ok: true, checkedAt: time.Now(),
	}
	if start := startAgySearchPage(t, policy, 4, retry.NextCursor); start == "" || start != clientPageStart {
		t.Fatalf("retry jumped from the client page start: got %q, want %q", start, clientPageStart)
	}
	if got := policy.historyBudgets[budgetKey].requests; got != 2 {
		t.Fatalf("same-page retry did not consume a request credit: %d", got)
	}
	last := assertAgySearchPage(t, observeAgySearchPage(t, policy, 4, nil, nil, head, pending),
		"first-of-retry-page", "git-unsettled")
	if last.NextCursor != "" || last.ListMeta["pageDisposition"] != "advance" {
		t.Fatalf("retry should have completed the page: %+v", last)
	}
}

func TestAgyGlobalListSearchLifecycle(t *testing.T) {
	t.Run("foreground takeover stops an already claimed page", func(t *testing.T) {
		fixture, projectDir, _ := newThreadSearchPolicy(t)
		router := fixture.router
		old, ok := router.claimAgyForeground("search", nil)
		if !ok {
			t.Fatal("old foreground was rejected")
		}
		startAgySearchPage(t, old.policy, 1, "")
		oldHistory := old.policy.pendingHistory["1"]
		var next *claudeForegroundLease
		old.policy.onAfterResponseClaim = func() {
			next, ok = router.claimAgyForeground("search", nil)
			if !ok {
				t.Fatal("replacement foreground was rejected")
			}
			startAgySearchPage(t, next.policy, 1, "")
		}
		row := agySearchTestRow("visible", projectDir, 10)
		oldPage := observeAgySearchPage(t, old.policy, 1, "internal-2", nil, row)
		if oldPage.forward || oldPage.policyErr != nil || len(oldPage.upstreamRequest) != 0 {
			t.Fatalf("retired search kept processing its page: %+v", oldPage)
		}
		old.policy.stopAgyGlobalListSearches()
		old.policy.close()
		old.policy.releaseHistoryInflight(oldHistory)
		probe := newAppServerGatewayPolicy(router, appServerRuntimeAgyID)
		if _, err := submitThreadListSearch(t, probe, 1, map[string]any{
			"searchTerm": "needle", "limit": 2, "sortKey": "updated_at",
		}); err == nil || err.data["reason"] != "history_request_in_flight" {
			t.Fatalf("retired search cleanup released the new lease's reservation: %+v", err)
		}
		assertAgySearchPage(t, observeAgySearchPage(t, next.policy, 1, nil, nil, row), "visible")
	})

	for _, ending := range []string{"write failure", "disconnect before observer handoff"} {
		t.Run(ending, func(t *testing.T) {
			policy, projectDir, _ := newThreadSearchPolicy(t)
			policy.runtimeID = appServerRuntimeAgyID
			startAgySearchPage(t, policy, 1, "")
			row := agySearchTestRow("visible", projectDir, 10)
			payload := agySearchPagePayload(t, 1, "internal-2", nil, row)
			reason, closeConn := forwardClaudeBridgeFrame(payload, nil, nil, policy, nil, func([]byte) error {
				if ending == "write failure" {
					return io.ErrClosedPipe
				}
				return nil
			})
			if ending == "write failure" {
				if !closeConn || !strings.HasPrefix(reason, "bridge_stdin_write") {
					t.Fatalf("internal write did not terminate forwarding: %q", reason)
				}
			} else {
				if closeConn || len(policy.pendingHistory) != 1 {
					t.Fatal("successful internal write did not keep the original request in flight")
				}
				policy.stopAgyGlobalListSearches()
				if policy.isClosed() {
					t.Fatal("observer cannot inherit a closed policy")
				}
			}
			if len(policy.pendingThreads) != 0 || len(policy.pendingClientRequests) != 0 || len(policy.pendingHistory) != 0 {
				t.Fatal("old connection retained a search registration")
			}
			newPolicy := newAppServerGatewayPolicy(policy.router, appServerRuntimeAgyID)
			startAgySearchPage(t, newPolicy, 1, "")
			assertAgySearchPage(t, observeAgySearchPage(t, newPolicy, 1, nil, nil, row), "visible")
		})
	}

	t.Run("old completion preserves a reused RPC id", func(t *testing.T) {
		policy, projectDir, _ := newThreadSearchPolicy(t)
		policy.runtimeID = appServerRuntimeAgyID
		startAgySearchPage(t, policy, 1, "")
		oldSeq, oldHistory := policy.pendingThreads["1"].pendingSeq, policy.pendingHistory["1"]
		policy.onAfterResponseClaim = func() {
			policy.finishAgyGlobalListSearch("1", oldSeq)
			startAgySearchPage(t, policy, 1, "")
		}
		row := agySearchTestRow("visible", projectDir, 10)
		old := observeAgySearchPage(t, policy, 1, nil, nil, row)
		policy.onAfterResponseClaim = nil
		policy.releaseHistoryInflight(oldHistory)
		if old.forward || old.policyErr != nil ||
			policy.pendingThreads["1"].pendingSeq <= oldSeq ||
			policy.pendingClientRequests["1"].method != "thread/list" ||
			policy.pendingHistory["1"].fingerprint != oldHistory.fingerprint {
			t.Fatal("original response completion altered a replacement registration")
		}
		probe := newAppServerGatewayPolicy(policy.router, appServerRuntimeAgyID)
		if _, err := submitThreadListSearch(t, probe, 1, map[string]any{
			"searchTerm": "needle", "limit": 2, "sortKey": "updated_at",
		}); err == nil || err.data["reason"] != "history_request_in_flight" {
			t.Fatalf("original response completion released the replacement fingerprint: %+v", err)
		}
		assertAgySearchPage(t, observeAgySearchPage(t, policy, 1, nil, nil, row), "visible")
	})
}

func submitThreadListSearch(t *testing.T, policy *appServerGatewayPolicy, id int, params map[string]any) ([]byte, *appServerGatewayPolicyError) {
	t.Helper()
	payload, err := json.Marshal(map[string]any{"id": id, "method": "thread/list", "params": params})
	if err != nil {
		t.Fatal(err)
	}
	return policy.validateClientFrame(websocket.TextMessage, payload)
}

func startAgySearchPage(t *testing.T, policy *appServerGatewayPolicy, id int, cursor string) string {
	t.Helper()
	params := map[string]any{"searchTerm": "needle", "limit": 2, "sortKey": "updated_at"}
	if cursor != "" {
		params["cursor"] = cursor
	}
	payload, err := submitThreadListSearch(t, policy, id, params)
	if err != nil {
		t.Fatal(err.message)
	}
	return gatewayOptionalStringParam(decodeGatewayParamsForTest(t, payload), "cursor")
}

func agySearchTestRow(id, cwd string, updatedAt int) map[string]any {
	return map[string]any{"id": id, "cwd": cwd, "name": "Needle", "updatedAt": updatedAt}
}

func agySearchPagePayload(t *testing.T, id int, next any, meta map[string]any, rows ...map[string]any) []byte {
	t.Helper()
	payload, err := json.Marshal(map[string]any{"id": id, "result": map[string]any{
		"data": rows, "nextCursor": next, "listMeta": meta,
	}})
	if err != nil {
		t.Fatal(err)
	}
	return payload
}

func observeAgySearchPage(t *testing.T, policy *appServerGatewayPolicy, id int, next any, meta map[string]any, rows ...map[string]any) upstreamFrameDecision {
	t.Helper()
	return policy.observeUpstreamFrameDecision(websocket.TextMessage, agySearchPagePayload(t, id, next, meta, rows...))
}

type agySearchTestPage struct {
	Data            []struct{ ID string } `json:"data"`
	NextCursor      string                `json:"nextCursor"`
	BackwardsCursor string                `json:"backwardsCursor"`
	ListMeta        map[string]any        `json:"listMeta"`
}

func assertAgySearchPage(t *testing.T, decision upstreamFrameDecision, wantIDs ...string) agySearchTestPage {
	t.Helper()
	if !decision.forward || decision.policyErr != nil || len(decision.upstreamRequest) != 0 {
		t.Fatalf("expected a client page: %+v", decision)
	}
	var response struct{ Result agySearchTestPage }
	if err := json.Unmarshal(decision.forwardPayload, &response); err != nil {
		t.Fatal(err)
	}
	gotIDs := make([]string, 0, len(response.Result.Data))
	for _, row := range response.Result.Data {
		gotIDs = append(gotIDs, row.ID)
	}
	if !slices.Equal(gotIDs, wantIDs) {
		t.Fatalf("page rows = %v, want %v", gotIDs, wantIDs)
	}
	return response.Result
}

func TestThreadListSearchInflightByRuntime(t *testing.T) {
	for _, runtimeID := range []string{"agy", "claude", "codex"} {
		t.Run(runtimeID, func(t *testing.T) {
			policy, _, _ := newThreadSearchPolicy(t)
			policy.runtimeID = runtimeID
			assertInFlight := func(err *appServerGatewayPolicyError) {
				t.Helper()
				if err == nil || err.data["reason"] != "history_request_in_flight" {
					t.Fatalf("expected history_request_in_flight, got %+v", err)
				}
			}

			if _, err := submitThreadListSearch(t, policy, 1, map[string]any{
				"searchTerm": "Desktop", "sourceKinds": []string{"cli"}, "limit": 10,
			}); err != nil {
				t.Fatal(err.message)
			}
			_, err := submitThreadListSearch(t, policy, 2, map[string]any{
				"searchTerm": "Mobile", "sourceKinds": []string{"cli"}, "limit": 10,
			})
			if runtimeID == "codex" {
				assertInFlight(err)
			} else if err != nil {
				t.Fatalf("different search term was rejected: %+v", err)
			}
			_, err = submitThreadListSearch(t, policy, 3, map[string]any{
				"searchTerm": " DESKTOP ", "sourceKinds": []string{"cli"}, "limit": 10, "ignored": true,
			})
			assertInFlight(err)
			if _, err := submitThreadListSearch(t, policy, 4, map[string]any{
				"searchTerm": "Desktop", "sourceKinds": []string{"vscode"}, "limit": 10,
			}); err != nil {
				t.Fatalf("different sourceKinds were rejected: %+v", err)
			}
			if _, err := submitThreadListSearch(t, policy, 5, map[string]any{
				"searchTerm": "Desktop", "sourceKinds": []string{"cli"}, "limit": 11,
			}); err != nil {
				t.Fatalf("different client limit was rejected: %+v", err)
			}
		})
	}
	t.Run("claude Unicode search identity", func(t *testing.T) {
		policy, _, _ := newThreadSearchPolicy(t)
		policy.runtimeID = appServerRuntimeClaudeID
		for index, term := range []string{"İzin", "izin", "ΟΣ"} {
			if _, err := submitThreadListSearch(t, policy, index+1, map[string]any{"searchTerm": term}); err != nil {
				t.Fatalf("distinct search term %q could not run concurrently: %+v", term, err)
			}
		}
		if _, err := submitThreadListSearch(t, policy, 4, map[string]any{"searchTerm": "ος"}); err == nil || err.data["reason"] != "history_request_in_flight" {
			t.Fatalf("equivalent Greek search term did not deduplicate: %+v", err)
		}
	})
	t.Run("agy authorized scopes", func(t *testing.T) {
		policy, projectDir, browseDir := newThreadSearchPolicy(t)
		policy.runtimeID = appServerRuntimeAgyID
		alias := filepath.Join(browseDir, "project-alias")
		if err := os.Symlink(projectDir, alias); err != nil {
			t.Fatal(err)
		}
		submit := func(id int, cwd any, cursor, direction string) ([]byte, *appServerGatewayPolicyError) {
			t.Helper()
			params := map[string]any{"cwd": cwd, "searchTerm": "needle", "limit": 1, "sortKey": "updated_at"}
			if cursor != "" {
				params["cursor"] = cursor
			}
			if direction != "" {
				params["sortDirection"] = direction
			}
			return submitThreadListSearch(t, policy, id, params)
		}
		for id, cwd := range []any{nil, projectDir, []string{browseDir}, []string{projectDir, browseDir}} {
			if _, err := submit(id+1, cwd, "", ""); err != nil {
				t.Fatalf("distinct scope %v could not run concurrently: %+v", cwd, err)
			}
		}
		for id, equivalent := range [][]string{{alias}, {browseDir, alias, projectDir}} {
			if _, err := submit(id+5, equivalent, "", "desc"); err == nil || err.data["reason"] != "history_request_in_flight" {
				t.Fatalf("equivalent scope %v with explicit desc did not deduplicate: %+v", equivalent, err)
			}
		}
		if _, err := submit(11, projectDir, "", "asc"); err != nil {
			t.Fatalf("ascending search could not run concurrently with default descending search: %+v", err)
		}
		first := agySearchTestRow("first", projectDir, 10)
		extra := agySearchTestRow("extra", projectDir, 9)
		page := assertAgySearchPage(t, observeAgySearchPage(t, policy, 2, nil, nil, first, extra), "first")
		if page.NextCursor == "" {
			t.Fatal("missing scoped forward cursor")
		}
		for id, different := range []any{nil, browseDir, []string{browseDir, projectDir}} {
			if _, err := submit(id+7, different, page.NextCursor, ""); err == nil || !strings.Contains(err.message, "cursor") {
				t.Fatalf("scope %v accepted another scope's cursor: %+v", different, err)
			}
		}
		if _, err := submit(10, []string{alias, projectDir}, page.NextCursor, ""); err != nil {
			t.Fatalf("equivalent scope rejected the cursor: %+v", err)
		}
		assertAgySearchPage(t, observeAgySearchPage(t, policy, 10, nil, nil, extra), "extra")
	})
}

func TestAppServerGatewayThreadSearchParamsAreStrictlyRebuilt(t *testing.T) {
	if _, ok := appServerAllowedMethods["thread/search"]; !ok {
		t.Fatal("Codex gateway allowlist 应包含 thread/search")
	}
	valid := map[string]any{
		"searchTerm":    "  发布检查  ",
		"cursor":        "opaque-cursor",
		"limit":         json.Number("20"),
		"sortDirection": "asc",
		"sortKey":       "recency_at",
		"archived":      true,
		"sourceKinds":   []any{"cli", "appServer", "subAgentReview"},
		"unknown":       map[string]any{"approvalPolicy": "never", "secret": "must-drop"},
	}
	if err := validateGatewayThreadSearchParams(valid); err != nil {
		t.Fatalf("0.147.0 合法 search params 不应被拒绝：%v", err)
	}
	safe := sanitizedGatewayThreadSearchParams(valid)
	assertGatewayParamsOnly(t, safe, "searchTerm", "cursor", "limit", "sortDirection", "sortKey", "archived", "sourceKinds")
	if safe["searchTerm"] != "发布检查" {
		t.Fatalf("searchTerm 应 trim 后转发：%v", safe)
	}
	if _, exists := safe["unknown"]; exists {
		t.Fatalf("未知参数必须剔除，不能透传任意 JSON：%v", safe)
	}
	if err := validateGatewayThreadSearchParams(map[string]any{"searchTerm": "x", "limit": json.Number("0"), "cursor": ""}); err != nil {
		t.Fatalf("0.147.0 schema 允许 uint32 limit=0 与空字符串 cursor：%v", err)
	}

	cases := []struct {
		name   string
		params map[string]any
		want   string
	}{
		{name: "missing term", params: map[string]any{}, want: "searchTerm"},
		{name: "blank term", params: map[string]any{"searchTerm": " \n "}, want: "非空字符串"},
		{name: "term too long", params: map[string]any{"searchTerm": strings.Repeat("a", appServerGatewayThreadSearchTermMaxBytes+1)}, want: "不能超过"},
		{name: "negative limit", params: map[string]any{"searchTerm": "x", "limit": json.Number("-1")}, want: "非负整数"},
		{name: "limit over max", params: map[string]any{"searchTerm": "x", "limit": json.Number("51")}, want: "不能超过 50"},
		{name: "cursor not string", params: map[string]any{"searchTerm": "x", "cursor": 1}, want: "cursor 必须是字符串"},
		{name: "bad sort direction", params: map[string]any{"searchTerm": "x", "sortDirection": "newest"}, want: "sortDirection 不支持"},
		{name: "bad sort key", params: map[string]any{"searchTerm": "x", "sortKey": "score"}, want: "sortKey 不支持"},
		{name: "bad archived", params: map[string]any{"searchTerm": "x", "archived": "true"}, want: "archived 必须是布尔值"},
		{name: "source kinds not array", params: map[string]any{"searchTerm": "x", "sourceKinds": "cli"}, want: "字符串数组"},
		{name: "unknown source kind", params: map[string]any{"searchTerm": "x", "sourceKinds": []any{"mobile"}}, want: "sourceKinds 不支持"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if err := validateGatewayThreadSearchParams(tc.params); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("非法参数应包含 %q，got=%v", tc.want, err)
			}
		})
	}
}

func TestAppServerGatewayThreadSearchFiltersScopesAndRegistersVisibleThreads(t *testing.T) {
	policy, projectDir, browseDir := newThreadSearchPolicy(t)
	outsideDir := t.TempDir()
	request := []byte(`{"jsonrpc":"2.0","id":1,"method":"thread/search","params":{` +
		`"searchTerm":"  release  ","cursor":"request-cursor","limit":2,"sortDirection":"desc",` +
		`"sortKey":"updated_at","archived":false,"sourceKinds":["cli","appServer"],"unknown":"drop-me"}}`)
	forwardedRequest, policyErr := policy.validateClientFrame(websocket.TextMessage, request)
	if policyErr != nil {
		t.Fatalf("合法 thread/search 请求不应被拒绝：%+v", policyErr)
	}
	params := decodeGatewayParamsForTest(t, forwardedRequest)
	assertGatewayParamsOnly(t, params, "searchTerm", "cursor", "limit", "sortDirection", "sortKey", "archived", "sourceKinds")
	if params["searchTerm"] != "release" || params["cursor"] != "request-cursor" {
		t.Fatalf("重建后的 search params 异常：%v", params)
	}

	response := map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"result": map[string]any{
			"data": []any{
				map[string]any{"snippet": "outside-snippet-secret", "thread": map[string]any{"id": "outside-thread", "cwd": outsideDir, "preview": "outside-preview-secret"}},
				map[string]any{"snippet": "allowed-project-snippet", "thread": map[string]any{"id": "project-thread", "cwd": projectDir, "preview": "allowed-project"}, "unknown": "item-extra-secret"},
				map[string]any{"snippet": "missing-cwd-snippet-secret", "thread": map[string]any{"id": "missing-cwd-thread", "preview": "missing-cwd-preview-secret"}},
				map[string]any{"snippet": "malformed-cwd-snippet-secret", "thread": map[string]any{"id": "malformed-cwd-thread", "cwd": 123}},
				map[string]any{"snippet": "relative-cwd-snippet-secret", "thread": map[string]any{"id": "relative-cwd-thread", "cwd": "relative/workspace"}},
				map[string]any{"snippet": "allowed-browse-snippet", "thread": map[string]any{"id": "browse-thread", "cwd": browseDir, "preview": "allowed-browse"}},
				map[string]any{"snippet": "over-limit-snippet-secret", "thread": map[string]any{"id": "over-limit-thread", "cwd": projectDir, "preview": "over-limit-preview-secret"}},
			},
			"nextCursor":      "next-page-cursor",
			"backwardsCursor": "previous-page-cursor",
			"unknown":         "result-root-secret",
		},
		"unknown": "response-root-secret",
	}
	rawResponse, err := json.Marshal(response)
	if err != nil {
		t.Fatal(err)
	}
	forwardedResponse, forward, upstreamPolicyErr := policy.observeUpstreamFrame(websocket.TextMessage, rawResponse)
	if upstreamPolicyErr != nil || !forward {
		t.Fatalf("混合权限 search response 应过滤后转发：forward=%v err=%+v", forward, upstreamPolicyErr)
	}
	for _, secret := range []string{
		"outside-snippet-secret", "outside-preview-secret", "missing-cwd-snippet-secret", "missing-cwd-preview-secret",
		"malformed-cwd-snippet-secret", "relative-cwd-snippet-secret", "over-limit-snippet-secret", "over-limit-preview-secret",
		"item-extra-secret", "result-root-secret", "response-root-secret",
	} {
		if bytes.Contains(forwardedResponse, []byte(secret)) {
			t.Fatalf("过滤后的搜索响应泄漏了 %q：%s", secret, forwardedResponse)
		}
	}
	var decoded struct {
		Result struct {
			Data []struct {
				Snippet string `json:"snippet"`
				Thread  struct {
					ID  string `json:"id"`
					CWD string `json:"cwd"`
				} `json:"thread"`
			} `json:"data"`
			NextCursor      string `json:"nextCursor"`
			BackwardsCursor string `json:"backwardsCursor"`
		} `json:"result"`
	}
	if err := json.Unmarshal(forwardedResponse, &decoded); err != nil {
		t.Fatal(err)
	}
	if len(decoded.Result.Data) != 2 || decoded.Result.Data[0].Thread.ID != "project-thread" || decoded.Result.Data[1].Thread.ID != "browse-thread" {
		t.Fatalf("只应保留前两个有授权 cwd 的搜索结果：%s", forwardedResponse)
	}
	if decoded.Result.NextCursor != "next-page-cursor" || decoded.Result.BackwardsCursor != "previous-page-cursor" {
		t.Fatalf("合法 pagination cursor 必须保留：%+v", decoded.Result)
	}

	for _, threadID := range []string{"project-thread", "browse-thread"} {
		if _, ok := policy.allowedThread(threadID); !ok {
			t.Fatalf("可见搜索结果必须进入 allowed thread registry：%s", threadID)
		}
		if _, ok := policy.router.gatewayThread("codex", threadID); !ok {
			t.Fatalf("可见搜索结果必须进入跨连接 gateway registry：%s", threadID)
		}
	}
	for _, threadID := range []string{"outside-thread", "missing-cwd-thread", "malformed-cwd-thread", "relative-cwd-thread", "over-limit-thread"} {
		if _, ok := policy.allowedThread(threadID); ok {
			t.Fatalf("被过滤或超出响应 limit 的 thread 不能进入 registry：%s", threadID)
		}
	}
	reconnected := &appServerGatewayPolicy{
		router:                policy.router,
		runtimeID:             "codex",
		pendingThreads:        map[string]appServerGatewayPendingThreadRequest{},
		pendingServerRequests: map[string]appServerGatewayPendingServerRequest{},
		pendingHistory:        map[string]appServerGatewayPendingHistoryRequest{},
		historyBudgets:        map[string]appServerGatewayHistoryBudget{},
		allowedThreads:        map[string]appServerGatewayAllowedThread{},
	}
	if _, err := reconnected.validateClientFrame(websocket.TextMessage, []byte(`{"id":2,"method":"thread/read","params":{"threadId":"project-thread","includeTurns":false}}`)); err != nil {
		t.Fatalf("搜索登记后的 thread/read 应可用：%+v", err)
	}
	resume := []byte(fmt.Sprintf(`{"id":3,"method":"thread/resume","params":{"threadId":"project-thread","cwd":%q}}`, projectDir))
	if _, err := reconnected.validateClientFrame(websocket.TextMessage, resume); err != nil {
		t.Fatalf("搜索登记后的 thread/resume 应可用：%+v", err)
	}
	if _, err := policy.validateClientFrame(websocket.TextMessage, []byte(`{"id":4,"method":"thread/read","params":{"threadId":"outside-thread"}}`)); err == nil {
		t.Fatal("越权搜索结果不能获得后续 thread/read 权限")
	}
}

func TestAppServerGatewayThreadSearchUsesHistoryResponseCap(t *testing.T) {
	oldCap := appServerGatewayHistoryResponseCapBytes
	appServerGatewayHistoryResponseCapBytes = 512
	t.Cleanup(func() { appServerGatewayHistoryResponseCapBytes = oldCap })

	policy, projectDir, _ := newThreadSearchPolicy(t)
	request := []byte(`{"id":11,"method":"thread/search","params":{"searchTerm":"large","limit":1}}`)
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, request); policyErr != nil {
		t.Fatalf("合法 search 请求不应被拒绝：%+v", policyErr)
	}
	response := []byte(fmt.Sprintf(
		`{"id":11,"result":{"data":[{"snippet":%q,"thread":{"id":"large-thread","cwd":%q}}]}}`,
		strings.Repeat("x", 1024), projectDir,
	))
	_, forward, policyErr := policy.observeUpstreamFrame(websocket.TextMessage, response)
	if forward || policyErr == nil || !policyErr.historyResponseBlocked {
		t.Fatalf("thread/search 必须复用 history response cap：forward=%v err=%+v", forward, policyErr)
	}
	if policyErr.data["method"] != "thread/search" || policyErr.data["reason"] != "history_response_too_large" {
		t.Fatalf("search cap 错误应带稳定原因和 method：%+v", policyErr.data)
	}
	if _, ok := policy.allowedThread("large-thread"); ok {
		t.Fatal("被 response cap 阻断的 thread 不能进入 registry")
	}
}

func TestAppServerGatewayThreadSearchRejectsMalformedResponse(t *testing.T) {
	policy, _, _ := newThreadSearchPolicy(t)
	request := []byte(`{"id":21,"method":"thread/search","params":{"searchTerm":"malformed"}}`)
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, request); policyErr != nil {
		t.Fatalf("合法 search 请求不应被拒绝：%+v", policyErr)
	}
	malformed := []byte(`{"id":21,"result":{"data":{"snippet":"must-not-forward"},"nextCursor":"next"}}`)
	_, forward, policyErr := policy.observeUpstreamFrame(websocket.TextMessage, malformed)
	if forward || policyErr == nil || policyErr.target != "client" || !strings.Contains(policyErr.message, "data 必须是数组") {
		t.Fatalf("畸形 search response 必须 fail-closed：forward=%v err=%+v", forward, policyErr)
	}
	if strings.Contains(policyErr.message, "must-not-forward") {
		t.Fatalf("畸形上游内容不能进入客户端错误：%+v", policyErr)
	}
}

func TestAgySearchUnifiedScopeAndInternalFieldStripping(t *testing.T) {
	newRows := func(projectDir string) []map[string]any {
		return []map[string]any{
			{
				"id":            "native-only",
				"cwd":           projectDir,
				"name":          "原生正文标题",
				"preview":       "仅原生首条正文词 UNIQUE_NATIVE_TOKEN",
				"searchPreview": "原生正文标题",
				"updatedAt":     50,
			},
			{
				"id":            "empty-base-native",
				"cwd":           projectDir,
				"name":          "",
				"preview":       "空基线原生词 EMPTY_BASE_NATIVE_TOKEN",
				"searchPreview": "",
				"updatedAt":     40,
			},
			{
				"id":            "title-match",
				"cwd":           projectDir,
				"name":          "标题命中词 MATCH_TITLE_TOKEN",
				"preview":       "标题命中会话的原生正文",
				"searchPreview": "标题命中词 MATCH_TITLE_TOKEN",
				"updatedAt":     30,
			},
			{
				"id":            "overlay-match",
				"cwd":           projectDir,
				"name":          "普通标题",
				"preview":       "覆盖预览命中词 MATCH_OVERLAY_TOKEN",
				"searchPreview": "覆盖预览命中词 MATCH_OVERLAY_TOKEN",
				"updatedAt":     20,
			},
			{
				"id":        "legacy-adapter",
				"cwd":       projectDir,
				"name":      "旧适配器标题",
				"preview":   "旧适配器预览词 LEGACY_PREVIEW_TOKEN",
				"updatedAt": 10,
			},
			{
				"id":            "null-search-preview",
				"cwd":           projectDir,
				"name":          "空值兼容标题",
				"preview":       "空值兼容预览词 NULL_FALLBACK_TOKEN",
				"searchPreview": nil,
				"updatedAt":     5,
			},
		}
	}

	assertNoSearchPreviewLeaked := func(t *testing.T, payload []byte) []map[string]any {
		t.Helper()
		var envelope struct {
			Result struct {
				Data []map[string]any `json:"data"`
			} `json:"result"`
		}
		if err := json.Unmarshal(payload, &envelope); err != nil {
			t.Fatalf("failed to unmarshal thread/list response: %v", err)
		}
		for _, item := range envelope.Result.Data {
			if _, leaked := item["searchPreview"]; leaked {
				t.Fatalf("internal field searchPreview must not leak to client: %v", item)
			}
		}
		return envelope.Result.Data
	}

	t.Run("global search matches searchPreview instead of enriched preview and strips internal field", func(t *testing.T) {
		for idx, tc := range []struct {
			term        string
			wantIDs     []string
			wantPreview string
		}{
			{term: "UNIQUE_NATIVE_TOKEN"},
			{term: "EMPTY_BASE_NATIVE_TOKEN"},
			{term: "MATCH_TITLE_TOKEN", wantIDs: []string{"title-match"}, wantPreview: "标题命中会话的原生正文"},
			{term: "MATCH_OVERLAY_TOKEN", wantIDs: []string{"overlay-match"}, wantPreview: "覆盖预览命中词 MATCH_OVERLAY_TOKEN"},
			{term: "LEGACY_PREVIEW_TOKEN", wantIDs: []string{"legacy-adapter"}, wantPreview: "旧适配器预览词 LEGACY_PREVIEW_TOKEN"},
			{term: "NULL_FALLBACK_TOKEN", wantIDs: []string{"null-search-preview"}, wantPreview: "空值兼容预览词 NULL_FALLBACK_TOKEN"},
		} {
			t.Run(tc.term, func(t *testing.T) {
				policy, projectDir, _ := newThreadSearchPolicy(t)
				policy.runtimeID = appServerRuntimeAgyID
				id := idx + 1
				if _, err := submitThreadListSearch(t, policy, id, map[string]any{
					"searchTerm": tc.term,
					"sortKey":    "updated_at",
					"limit":      10,
				}); err != nil {
					t.Fatal(err.message)
				}
				decision := observeAgySearchPage(t, policy, id, nil, nil, newRows(projectDir)...)
				assertAgySearchPage(t, decision, tc.wantIDs...)
				items := assertNoSearchPreviewLeaked(t, decision.forwardPayload)
				if tc.wantPreview != "" {
					if len(items) != 1 || items[0]["preview"] != tc.wantPreview {
						t.Fatalf("expected preview %q, got %v", tc.wantPreview, items)
					}
				}
			})
		}
	})

	t.Run("scoped search and non-search lists strip searchPreview before forwarding to client", func(t *testing.T) {
		policy, projectDir, _ := newThreadSearchPolicy(t)
		policy.runtimeID = appServerRuntimeAgyID
		rows := newRows(projectDir)

		// 1) 指定目录搜索：仅原生正文词适配器过滤后返回空；标题与 overlay 命中返回对应行且剥离 searchPreview。
		if _, err := submitThreadListSearch(t, policy, 1, map[string]any{
			"cwd": projectDir, "searchTerm": "UNIQUE_NATIVE_TOKEN", "sortKey": "updated_at", "limit": 10,
		}); err != nil {
			t.Fatal(err.message)
		}
		assertAgySearchPage(
			t,
			policy.observeUpstreamFrameDecision(websocket.TextMessage, []byte(`{"id":1,"result":{"data":[],"nextCursor":null,"listMeta":null}}`)),
		)

		if _, err := submitThreadListSearch(t, policy, 2, map[string]any{
			"cwd": projectDir, "searchTerm": "MATCH_TITLE_TOKEN", "sortKey": "updated_at", "limit": 10,
		}); err != nil {
			t.Fatal(err.message)
		}
		scopedTitle := observeAgySearchPage(t, policy, 2, nil, nil, rows[2])
		assertAgySearchPage(t, scopedTitle, "title-match")
		titleItems := assertNoSearchPreviewLeaked(t, scopedTitle.forwardPayload)
		if len(titleItems) != 1 || titleItems[0]["preview"] != "标题命中会话的原生正文" {
			t.Fatalf("scoped search response lost enriched preview: %v", titleItems)
		}

		if _, err := submitThreadListSearch(t, policy, 3, map[string]any{
			"cwd": projectDir, "searchTerm": "MATCH_OVERLAY_TOKEN", "sortKey": "updated_at", "limit": 10,
		}); err != nil {
			t.Fatal(err.message)
		}
		scopedOverlay := observeAgySearchPage(t, policy, 3, nil, nil, rows[3])
		assertAgySearchPage(t, scopedOverlay, "overlay-match")
		assertNoSearchPreviewLeaked(t, scopedOverlay.forwardPayload)

		// 2) 非搜索的普通单目录与全局列表同样剥离 searchPreview。
		if _, err := submitThreadListSearch(t, policy, 4, map[string]any{
			"cwd": projectDir, "sortKey": "updated_at", "limit": 10,
		}); err != nil {
			t.Fatal(err.message)
		}
		scopedPlain := observeAgySearchPage(t, policy, 4, nil, nil, rows[0], rows[2])
		assertAgySearchPage(t, scopedPlain, "native-only", "title-match")
		assertNoSearchPreviewLeaked(t, scopedPlain.forwardPayload)

		if _, err := submitThreadListSearch(t, policy, 5, map[string]any{
			"sortKey": "updated_at", "limit": 10,
		}); err != nil {
			t.Fatal(err.message)
		}
		globalPlain := observeAgySearchPage(t, policy, 5, nil, nil, rows[0], rows[2])
		assertAgySearchPage(t, globalPlain, "native-only", "title-match")
		assertNoSearchPreviewLeaked(t, globalPlain.forwardPayload)
	})
}

func newThreadSearchPolicy(t *testing.T) (*appServerGatewayPolicy, string, string) {
	t.Helper()
	cfg, registry, _, projectDir := appServerGatewayBaseFixture(t)
	browseRoot := t.TempDir()
	browseDir := filepath.Join(browseRoot, "browse-workspace")
	if err := os.Mkdir(browseDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cfg.BrowseRoots = []string{browseRoot}
	router := &Router{
		cfg:            cfg,
		projects:       registry,
		monitor:        newRelayMonitor(),
		historyMedia:   newAppServerHistoryMediaStore(),
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
	}
	return &appServerGatewayPolicy{
		router:                router,
		runtimeID:             "codex",
		pendingThreads:        map[string]appServerGatewayPendingThreadRequest{},
		pendingServerRequests: map[string]appServerGatewayPendingServerRequest{},
		pendingHistory:        map[string]appServerGatewayPendingHistoryRequest{},
		historyBudgets:        map[string]appServerGatewayHistoryBudget{},
		allowedThreads:        map[string]appServerGatewayAllowedThread{},
	}, projectDir, browseDir
}
