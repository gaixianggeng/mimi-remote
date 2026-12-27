package httpapi

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
	"github.com/gorilla/websocket"
)

func TestPushResultIsOnlyInAuthorizedOptInResponse(t *testing.T) {
	provider := newFakePushProvider(t)
	configPath := filepath.Join(t.TempDir(), "config.json")
	server, router := pushTestFixtureWith(t, "ws://unused", provider.server.URL, pushFixtureOptions{configPath: configPath, seedThread: true})
	requestRegistration(t, server, "PUT", registrationPath, "", registrationRequest("register", "current", 0), 200)
	p := newAppServerGatewayPolicy(router, "codex")
	for _, frame := range []string{
		`{"method":"item/completed","params":{"threadId":"thread-1","turnId":"turn-one","item":{"type":"agentMessage","phase":"final_answer","id":"answer-1","text":"本轮结果已生成。"}}}`,
		`{"method":"item/completed","params":{"threadId":"thread-1","turnId":"other","item":{"type":"agentMessage","phase":"final_answer","id":"other","text":"other turn"}}}`,
		`{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-one","status":"completed","items":[]}}}`,
	} {
		if _, forward, err := p.observeUpstreamFrame(websocket.TextMessage, []byte(frame)); err != nil || !forward {
			t.Fatalf("frame rejected: %v", err)
		}
	}
	notification := provider.waitFor(t, pushbridge.EventTurnCompleted)
	route := "/api/push/actions/route?device_id=phone&action_id=" + notification["action_id"].(string)
	if response := requestRegistration(t, server, "GET", route, "current", nil, 200); response["result_preview"] != nil {
		t.Fatal("reconciliation may not fetch content")
	}
	route += "&include_result=1"
	if requestRegistration(t, server, "GET", route, "bad", nil, 403)["result_preview"] != nil {
		t.Fatal("returned a preview for an invalid ticket")
	}
	var want map[string]any
	if err := json.Unmarshal(readProtocolFixture(t, "notification-result.json"), &want); err != nil {
		t.Fatal(err)
	}
	want["cwd"] = router.cfg.Projects[0].Path
	got := requestRegistration(t, server, "GET", route, "current", nil, 200)
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("different notification response: %v", got)
	}
	payload, _ := json.Marshal(notification)
	routes, err := os.ReadFile(filepath.Join(filepath.Dir(configPath), pushRouteStoreFileName))
	if err != nil || bytes.Contains(payload, []byte("本轮")) || bytes.Contains(routes, []byte("本轮")) {
		t.Fatal("reply must stay out of the provider and durable route file", err)
	}
	// 无正文的常规对账也不能用推送的旧 cwd 覆盖真实线程的当前目录。
	router.allowGatewayThread(appServerGatewayAllowedThread{id: "thread-1", runtimeID: "codex", scopeID: "demo",
		cwd: filepath.Join(router.cfg.Projects[0].Path, "moved")})
	for range 2 {
		if requestRegistration(t, server, "GET", route, "current", nil, 200)["result_preview"] != nil {
			t.Fatal("stale route restored the old working directory")
		}
	}
	router.gatewayThreadsMu.Lock()
	delete(router.gatewayThreads, gatewayThreadCacheKey("codex", "thread-1"))
	router.gatewayThreadsMu.Unlock()
	for range 2 {
		if requestRegistration(t, server, "GET", route, "current", nil, 200)["result_preview"] != nil {
			t.Fatal("restoring a route alone cannot authorize cached content")
		}
	}
}

func TestPushResultTerminalFrameFiltersPrivateItems(t *testing.T) {
	for _, tc := range []struct{ name, item, want string }{
		{"final", `{"id":"i","type":"agentMessage","phase":"final_answer","text":"reply"}`, "reply"},
		{"tool", `{"id":"i","type":"commandExecution","text":"secret"}`, ""},
		{"question", `{"id":"i","type":"agentMessage","phase":"final_answer","text":"question","questions":[{"title":"confirm"}]}`, ""},
		{"commentary", `{"id":"i","type":"agentMessage","phase":"commentary","text":"secret"}`, ""},
		{"oversized", `{"id":"i","type":"agentMessage","phase":"final_answer","text":"` + strings.Repeat("a", 32769) + `"}`, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			provider := newFakePushProvider(t)
			server, router := pushTestFixture(t, "ws://unused", provider.server.URL)
			requestRegistration(t, server, "PUT", registrationPath, "", registrationRequest("register", "current", 0), 200)
			p := newAppServerGatewayPolicy(router, "codex")
			frame := `{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"one","status":"completed","items":[` + tc.item + `]}}}`
			p.observeUpstreamFrame(websocket.TextMessage, []byte(frame))
			n := provider.waitFor(t, pushbridge.EventTurnCompleted)
			path := "/api/push/actions/route?device_id=phone&include_result=1&action_id=" + n["action_id"].(string)
			preview, _ := requestRegistration(t, server, "GET", path, "current", nil, 200)["result_preview"].(map[string]any)
			text, _ := preview["text"].(string)
			if preview["turn_id"] != "one" || text != tc.want {
				t.Fatal("unexpected turn identity or preview content")
			}
		})
	}
}

func TestPushResultRequiresCompletionAndExpires(t *testing.T) {
	provider := newFakePushProvider(t)
	server, r := pushTestFixture(t, "ws://unused", provider.server.URL)
	requestRegistration(t, server, "PUT", registrationPath, "", registrationRequest("register", "current", 0), 200)
	cwd := r.cfg.Projects[0].Path
	r.allowGatewayThread(appServerGatewayAllowedThread{id: "thread-1", runtimeID: "claude", cwd: cwd, scopeID: "demo"})
	p := newAppServerGatewayPolicy(r, "claude")
	item := []byte(`{"method":"item/completed","params":{"threadId":"thread-1","turnId":"one","item":{"id":"output","type":"agentMessage","phase":null,"text":"answer"}}}`)
	p.observeUpstreamFrame(websocket.TextMessage, item)
	record := pushbridge.LocateRecord{Kind: "message", Event: pushbridge.EventTurnCompleted, Runtime: "claude", ThreadID: "thread-1", MessageID: "turn:one", ScopeID: "demo", CWD: cwd}
	if got, _ := r.notificationResult(record); got.Text != "" {
		t.Fatal("pending item must be invisible")
	}
	p.observeUpstreamFrame(websocket.TextMessage, []byte(`{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"one","status":"completed","items":[]}}}`))
	provider.waitFor(t, pushbridge.EventTurnCompleted)
	p.observeUpstreamFrame(websocket.TextMessage, bytes.Replace(item, []byte("answer"), []byte("replay"), 1))
	if got, ok := r.notificationResult(record); !ok || got.Text != "answer" {
		t.Fatal("empty terminal frame lost the final item or a replay overwrote it")
	}
	r.resultPreviews.mu.Lock()
	r.resultPreviews.entries[notificationResultKey{"claude", "thread-1", "one", "demo", cwd}].expires = time.Now().Add(-time.Second)
	r.resultPreviews.mu.Unlock()
	if got, ok := r.notificationResult(record); !ok || got.Text != "" || got.ItemID != "" || got.TurnID != "one" {
		t.Fatal("expired content should leave only the authorized turn ID")
	}
}
