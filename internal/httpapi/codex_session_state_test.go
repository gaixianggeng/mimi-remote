package httpapi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func TestCodexPageReadStates(t *testing.T) {
	for _, global := range []bool{false, true} {
		p, dir := newCodexInboundPolicyForTest(t)
		id := json.RawMessage("1")
		if err := p.rememberPendingThreadRequest(&id, appServerGatewayPendingThreadRequest{
			method: "thread/list", globalDiscovery: global, cwd: dir, scopeID: "project",
		}); err != nil {
			t.Fatal(err)
		}
		payload := []byte(fmt.Sprintf(`{"id":1,"result":{"data":[{"id":"a","cwd":%q,"status":{"type":"notLoaded"}}],"nextCursor":null,"readStates":{"a":{"firstUnread":{"type":"turn","turnId":"one"},"revision":"current","extra":"discard"},"filtered":{"revision":"unauthorized"}}}}`, dir))
		out, forward, err := p.observeUpstreamFrame(websocket.TextMessage, payload)
		if err != nil || !forward || bytes.Contains(out, []byte("unauthorized")) || bytes.Contains(out, []byte("discard")) || !bytes.Contains(out, []byte("current")) {
			t.Fatalf("page global=%t forward=%t err=%v result=%s", global, forward, err, out)
		}
	}
	if pageReadStates("codex", nil, nil) != nil || string(pageReadStates("codex", json.RawMessage("null"), nil)) != "null" || string(pageReadStates("codex", json.RawMessage("{}"), nil)) != "{}" {
		t.Fatal("missing, null, and empty must remain distinct")
	}
}

func TestCodexReadStateEdits(t *testing.T) {
	const edit = `{"id":1,"method":"thread/readState/update","params":{"threadId":"allowed","expectedRevision":"v1","operation":{"type":"read"}}}`
	for _, tc := range []struct {
		name    string
		payload string
		deny    bool
	}{
		{"read", edit, false},
		{"unread", strings.Replace(edit, `"read"`, `"unread"`, 1), false},
		{"unsupported", strings.Replace(edit, `"read"`, `"force"`, 1), true},
		{"missing revision", strings.Replace(edit, "v1", "", 1), true},
		{"other", strings.Replace(edit, "allowed", "other", 1), true},
		{"extra", strings.Replace(edit, `"read"`, `"read","force":true`, 1), true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, _ := newCodexInboundPolicyForTest(t)
			_, err := p.validateClientFrame(websocket.TextMessage, []byte(tc.payload))
			if (err != nil) != tc.deny {
				t.Fatalf("unexpected edit decision %v", err)
			}
		})
	}
	for _, restrict := range []func(*appServerGatewayAllowedThread){
		func(a *appServerGatewayAllowedThread) { a.readOnlySubagent = true; a.readOnly = true },
		func(a *appServerGatewayAllowedThread) { a.readOnlyBrowseScope = true; a.readOnly = true },
		func(a *appServerGatewayAllowedThread) { a.pushSeededOnly = true },
		func(a *appServerGatewayAllowedThread) { a.cwdMissing = true },
		func(a *appServerGatewayAllowedThread) { a.scopeID = "revoked" },
	} {
		p, _ := newCodexInboundPolicyForTest(t)
		a := p.allowedThreads["allowed"]
		restrict(&a)
		p.allowedThreads["allowed"] = a
		if _, err := p.validateClientFrame(websocket.TextMessage, []byte(edit)); err == nil {
			t.Fatal("restricted edit")
		}
	}
	p, _ := newCodexInboundPolicyForTest(t)
	note := json.RawMessage(`{"threadId":"allowed","readState":{"revision":"next","firstUnread":null}}`)
	if !p.allowReadStateNotification(note) {
		t.Fatal("missing authorized change")
	}
	delete(p.allowedThreads, "allowed")
	if p.allowReadStateNotification(note) {
		t.Fatal("global cache only")
	}
	if _, err := p.validateClientFrame(websocket.TextMessage, []byte(edit)); err == nil {
		t.Fatal("global edit")
	}
}

func TestCodexReceiptBatchIncludesAllModelProviders(t *testing.T) {
	p, dir := newCodexInboundPolicyForTest(t)
	p.allowThread(appServerGatewayAllowedThread{
		id: "second", runtimeID: "codex", cwd: dir, scopeID: "project",
	})
	const request = `{"id":1,"method":"thread/list","params":{"mimiAppServerOnly":true,"useStateDbOnly":true,"limit":2,"includedThreadIds":["allowed","second"]}}`
	out, err := p.validateClientFrame(websocket.TextMessage, []byte(request))
	if err != nil {
		t.Fatal(err)
	}
	params := decodeGatewayParamsForTest(t, out)
	if providers, ok := params["modelProviders"].([]any); !ok || len(providers) != 0 {
		t.Fatal("authorized receipt batch must send an explicit empty modelProviders array")
	}
	assertGatewayParamsOnly(t, params, "modelProviders", "includedThreadIds", "limit", "useStateDbOnly")
	if string(mustRawMessageForGatewayTest(t, params["includedThreadIds"])) != `["allowed","second"]` ||
		params["limit"] != float64(2) || params["useStateDbOnly"] != true {
		t.Fatal("changed the authorized receipt batch")
	}
}

func TestReceiptProviderFilterDoesNotAffectOtherLists(t *testing.T) {
	for _, tc := range []struct {
		runtime string
		params  string
	}{
		{"codex", `{"limit":1}`},
		{"codex", `{"mimiAppServerOnly":true,"useStateDbOnly":true,"limit":1}`},
		{"codex", `{"cwd":%q,"limit":1,"cursor":"next","modelProviders":[]}`},
		{"claude", `{"limit":1,"modelProviders":["other"]}`},
	} {
		p, dir := newInboundPolicyForTest(t, tc.runtime)
		params := strings.Replace(tc.params, "%q", fmt.Sprintf("%q", dir), 1)
		request := `{"id":1,"method":"thread/list","params":` + params + `}`
		out, err := p.validateClientFrame(websocket.TextMessage, []byte(request))
		if err != nil {
			t.Fatal(err)
		}
		assertGatewayParamAbsent(t, decodeGatewayParamsForTest(t, out), "modelProviders", "includedThreadIds", "mimiAppServerOnly")
	}
}

func TestCodexVisibleReceiptBatch(t *testing.T) {
	const request = `{"id":1,"method":"thread/list","params":{"mimiAppServerOnly":true,"useStateDbOnly":true,"limit":1,"includedThreadIds":["allowed"]}}`
	for _, invalid := range []string{
		strings.Replace(request, `"limit"`, `"modelProviders":[],"limit"`, 1),
		strings.Replace(request, `"limit"`, `"modelProviders":["other"],"limit"`, 1),
		strings.Replace(request, "allowed", "unlisted", 1),
		strings.Replace(request, "true", "false", 1),
		strings.Replace(request, "1,\"included", "2,\"included", 1),
		strings.Replace(request, "\"limit\"", "\"cursor\":\"other\",\"limit\"", 1),
	} {
		p, _ := newCodexInboundPolicyForTest(t)
		if _, err := p.validateClientFrame(websocket.TextMessage, []byte(invalid)); err == nil {
			t.Fatal("accepted invalid receipt batch")
		}
	}
	for _, reason := range []string{"cursor", "revoked"} {
		p, dir := newCodexInboundPolicyForTest(t)
		if _, err := p.validateClientFrame(websocket.TextMessage, []byte(request)); err != nil {
			t.Fatal(err)
		}
		cursor := "null"
		if reason == "cursor" {
			cursor = `"next"`
		} else {
			delete(p.allowedThreads, "allowed")
		}
		payload := fmt.Sprintf(`{"id":1,"result":{"data":[{"id":"allowed","cwd":%q}],"nextCursor":%s,"readStates":{"allowed":{"revision":"v"}}}}`, dir, cursor)
		if _, forward, err := p.observeUpstreamFrame(websocket.TextMessage, []byte(payload)); forward || err == nil {
			t.Fatalf("accepted invalid batch response: %s", reason)
		}
	}
	for _, returned := range []string{"allowed", "other"} {
		p, dir := newCodexInboundPolicyForTest(t)
		out, err := p.validateClientFrame(websocket.TextMessage, []byte(request))
		if err != nil || !bytes.Contains(out, []byte("includedThreadIds")) || bytes.Contains(out, []byte("mimiAppServerOnly")) {
			t.Fatalf("invalid forwarding %v", err)
		}
		payload := fmt.Sprintf(`{"id":1,"result":{"data":[{"id":%q,"cwd":%q}],"nextCursor":null,"readStates":{"allowed":{"revision":"v"},"other":{"revision":"private"}}}}`, returned, dir)
		result, forward, policyErr := p.observeUpstreamFrame(websocket.TextMessage, []byte(payload))
		if returned == "allowed" {
			if policyErr != nil || !forward {
				t.Fatalf("incorrect authorized batch: forward=%v err=%v", forward, policyErr)
			}
			// cwd 也可能含 private。按回执键和值核对授权范围，不把目录名当作泄漏的版本。
			var response struct {
				Result struct {
					ReadStates map[string]struct {
						Revision string `json:"revision"`
					} `json:"readStates"`
				} `json:"result"`
			}
			if err := json.Unmarshal(result, &response); err != nil {
				t.Fatalf("decode authorized batch: %v", err)
			}
			states := response.Result.ReadStates
			if len(states) != 1 || states["allowed"].Revision != "v" || bytes.Contains(result, []byte(`"private"`)) {
				t.Fatal("expected only the requested thread and its authorized revision")
			}
		} else if forward || policyErr == nil {
			t.Fatal("upstream ignored filter")
		}
	}
}

func TestCodexDesktopStatusProbe(t *testing.T) {
	for _, tc := range []struct {
		end   string
		valid bool
	}{{`,"completedAt":null`, true}, {`,"completedAt":10`, true}, {"", false}, {`,"completedAt":"bad"`, false}} {
		p, _ := newCodexInboundPolicyForTest(t)
		p.router.codexWriterLocks = &stubGatewayWriterLocks{held: map[string]struct{}{"allowed": {}}, known: true}
		request := []byte(`{"id":1,"method":"thread/turns/list","params":{"threadId":"allowed","itemsView":"notLoaded","limit":1,"sortDirection":"desc","mimiStatusProbe":true}}`)
		out, err := p.validateClientFrame(websocket.TextMessage, request)
		if err != nil || bytes.Contains(out, []byte("mimiStatusProbe")) {
			t.Fatalf("probe admission %v", err)
		}
		payload := []byte(`{"id":1,"result":{"data":[{"id":"sample","status":"interrupted","startedAt":2` + tc.end + `,"items":[{"text":"unused"}]}]}}`)
		got, forward, err := p.observeUpstreamFrame(websocket.TextMessage, payload)
		if err != nil || !forward || bytes.Contains(got, []byte("unused")) || !bytes.Contains(got, []byte(`"writerHeldElsewhere":true`)) || bytes.Contains(got, []byte("sample")) != tc.valid {
			t.Fatalf("probe response %s %v", got, err)
		}
	}
}

func TestDesktopProbeOptionalStartTime(t *testing.T) {
	for _, tc := range []struct {
		name, start, want string
	}{
		{"omitted", "", "null"},
		{"unknown", `,"startedAt":null`, "null"},
		{"positive", `,"startedAt":2`, "2"},
		{"sameSecond", `,"startedAt":10`, "10"},
		{"zero", `,"startedAt":0`, ""},
		{"negative", `,"startedAt":-1`, ""},
		{"reversed", `,"startedAt":11`, ""},
		{"wrongType", `,"startedAt":"bad"`, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, _ := newCodexInboundPolicyForTest(t)
			p.router.codexWriterLocks = &stubGatewayWriterLocks{known: true}
			request := []byte(`{"id":1,"method":"thread/turns/list","params":{"threadId":"allowed","itemsView":"notLoaded","limit":1,"sortDirection":"desc","mimiStatusProbe":true}}`)
			if _, err := p.validateClientFrame(websocket.TextMessage, request); err != nil {
				t.Fatalf("probe admission %v", err)
			}
			payload := []byte(`{"id":1,"result":{"data":[{"id":"sample","status":"completed","completedAt":10` + tc.start + `,"items":[{"text":"unused"}]}]}}`)
			got, forward, err := p.observeUpstreamFrame(websocket.TextMessage, payload)
			var reply struct {
				Result struct {
					Data []map[string]json.RawMessage `json:"data"`
					Held *bool                        `json:"writerHeldElsewhere"`
				} `json:"result"`
			}
			if err != nil || !forward || json.Unmarshal(got, &reply) != nil || reply.Result.Held == nil || *reply.Result.Held {
				t.Fatal("expected a released writer and a valid probe response")
			}
			rows := reply.Result.Data
			if tc.want == "" {
				if len(rows) != 0 {
					t.Fatal("invalid time exposed as a valid boundary")
				}
				return
			}
			if len(rows) != 1 || len(rows[0]) != 4 || string(rows[0]["startedAt"]) != tc.want ||
				string(rows[0]["completedAt"]) != "10" || string(rows[0]["id"]) != `"sample"` || string(rows[0]["status"]) != `"completed"` {
				t.Fatal("probe lost an optional start or included non-boundary data")
			}
		})
	}
}
