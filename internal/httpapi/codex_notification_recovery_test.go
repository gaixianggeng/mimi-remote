package httpapi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
	"github.com/gorilla/websocket"
)

func TestCodexNotificationRestoresOnlyKnownTurnsAfterRestart(t *testing.T) {
	up := newBrokerUpstream(t)
	provider := newFakePushProvider(t)
	dir := t.TempDir()
	cfg := pushFixtureOptions{seedThread: true, projectDir: t.TempDir(), configPath: filepath.Join(dir, "config.json"),
		customize: func(c *config.Config) { c.AppServer.ApprovalBroker = nil }}
	server, old := pushTestFixtureWith(t, up.url, provider.server.URL, cfg)
	registerPushDeviceWithFields(t, server, "device-before", map[string]any{"terminal_only": true})
	policy := newAppServerGatewayPolicy(old, "codex")
	policy.observeUpstreamFrame(websocket.TextMessage, []byte(`{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"first","items":[{"type":"userMessage","text":"private sample"}]}}}`))
	acceptCodexQueue(t, policy, "last", true)
	policy.close()
	old.Shutdown()
	raw, err := config.ReadPrivatePreflightFile(filepath.Join(dir, codexPendingFilename), 1<<20)
	if err != nil {
		t.Fatal("missing private checklist")
	}
	if bytes.Contains(raw, []byte("private sample")) || bytes.Contains(raw, []byte(cfg.projectDir)) || bytes.Contains(raw, []byte("ticket")) {
		t.Fatal("pending record contains content or a directory")
	}
	var snapshot codexPendingSnapshot
	if json.Unmarshal(raw, &snapshot) != nil || len(snapshot.Tasks) != 2 {
		t.Fatal("pending turn and confirmed queue were not both persisted")
	}

	// 完成时间是整秒，必须严格晚于接收端登记。
	time.Sleep(time.Until(time.Now().Truncate(time.Second).Add(time.Second)))
	completed := time.Now().Unix()
	cfg.seedThread = false
	next, r := pushTestFixtureWith(t, up.url, provider.server.URL, cfg)
	conn := up.accept(t)
	registerPushDeviceWithFields(t, next, "device-after", map[string]any{"terminal_only": true})
	for _, method := range []string{"initialize", "initialized", "thread/read", "thread/turns/list"} {
		var request struct {
			ID     int    `json:"id"`
			Method string `json:"method"`
			Params struct {
				Thread       string `json:"threadId"`
				IncludeTurns bool   `json:"includeTurns"`
			} `json:"params"`
		}
		select {
		case payload := <-up.frames:
			if json.Unmarshal(payload, &request) != nil || request.Method != method {
				t.Fatalf("expected only %s", method)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("missing read request")
		}
		if method == "initialized" {
			continue
		}
		result := "{}"
		if method != "initialize" {
			if request.Params.Thread != "thread-1" || request.Params.IncludeTurns {
				t.Fatal("unscoped read")
			}
			if method == "thread/read" {
				result = fmt.Sprintf(`{"thread":{"id":"thread-1","cwd":%q}}`, cfg.projectDir)
			} else {
				result = fmt.Sprintf(`{"data":[{"id":"second","status":"completed","completedAt":%d,"items":[{"type":"userMessage","clientId":"last"}]},{"id":"first","status":"failed","completedAt":%d},{"id":"foreign","status":"interrupted","completedAt":%d}]}`, completed, completed, completed)
			}
		}
		up.emit(t, conn, fmt.Sprintf(`{"id":%d,"result":%s}`, request.ID, result))
	}
	body := provider.waitFor(t, pushbridge.EventTurnCompleted)
	if body["device_id"] != "device-before" {
		t.Fatal("historical result sent to new subscriber")
	}
	if !r.push.HasRecordedTurn("codex", "thread-1", "first") || r.push.HasRecordedTurn("codex", "thread-1", "foreign") {
		t.Fatal("incorrect history selection")
	}
	if s := r.codexObservationStatus(); s["pending"] != 0 || s["reconciled"] != 2 || s["suppressed"] != 1 {
		t.Fatal("incomplete reconciliation")
	}
	r.Shutdown()
	if provider.count() != 1 {
		t.Fatal("completed queue replayed more than once")
	}
}

func acceptCodexQueue(t *testing.T, p *appServerGatewayPolicy, id string, matched bool) {
	t.Helper()
	input := fmt.Sprintf(`{"id":1,"method":"thread/queue/add","params":{"threadId":"thread-1","clientUserMessageId":%q,"input":[{"type":"text","text":"private sample"}]}}`, id)
	if _, err := p.validateClientFrame(websocket.TextMessage, []byte(input)); err != nil {
		t.Fatal(err.message)
	}
	if !matched {
		id = "another"
	}
	result := fmt.Sprintf(`{"id":1,"result":{"queuedSubmission":{"id":"submission","clientUserMessageId":%q}}}`, id)
	if _, ok, err := p.observeUpstreamFrame(websocket.TextMessage, []byte(result)); !ok || err != nil {
		t.Fatal("queue response not forwarded")
	}
}

func TestCodexNotificationQueueConsumedAcrossObservers(t *testing.T) {
	provider := newFakePushProvider(t)
	server, r := pushTestFixture(t, "ws://unused", provider.server.URL)
	registerPushDeviceWithFields(t, server, "test-device", map[string]any{"terminal_only": true})
	one := newAppServerGatewayPolicy(r, "codex")
	two := newAppServerGatewayPolicy(r, "codex")
	defer one.close()
	defer two.close()
	one.observeUpstreamFrame(websocket.TextMessage, []byte(brokerTurnStartedFrame))
	acceptCodexQueue(t, one, "middle", true)
	acceptCodexQueue(t, one, "last", true)
	// 模拟 Windows 粗粒度时钟下同一毫秒内连续观察到开始与排队。
	sameTick := time.Now().UTC()
	r.codexNotifications.mu.Lock()
	for k, task := range r.codexNotifications.pending {
		task.Since = sameTick
		r.codexNotifications.pending[k] = task
	}
	r.codexNotifications.mu.Unlock()
	two.observeUpstreamFrame(websocket.TextMessage, []byte(brokerTurnDoneFrame))
	for _, client := range []string{"middle", "last"} {
		item := fmt.Sprintf(`{"method":"item/started","params":{"threadId":"thread-1","turnId":%q,"item":{"type":"userMessage","clientId":%q}}}`, client, client)
		two.observeUpstreamFrame(websocket.TextMessage, []byte(item))
		acceptCodexQueue(t, one, client, true)
		acceptCodexQueue(t, one, "unconfirmed", false)
		completed := fmt.Sprintf(`{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":%q,"status":"completed"}}}`, client)
		one.observeUpstreamFrame(websocket.TextMessage, []byte(completed))
		two.observeUpstreamFrame(websocket.TextMessage, []byte(completed))
	}
	provider.waitFor(t, pushbridge.EventTurnCompleted)
	if s := r.codexObservationStatus(); s["pending"] != 0 || s["suppressed"] != 2 {
		t.Fatal("queue was not consumed exactly once across observers")
	}
	r.Shutdown()
	if provider.count() != 1 {
		t.Fatal("queue emitted intermediate messages")
	}
}

func TestCodexNotificationHistoryRequiresExactScopeAndCompletion(t *testing.T) {
	provider := newFakePushProvider(t)
	server, r := pushTestFixture(t, "ws://unused", provider.server.URL)
	registerPushDevice(t, server, "test-device")
	o := r.codexNotifications
	task := codexTask{codexTaskKey: codexTaskKey{Thread: "thread-1", Turn: "known"}, Scope: "demo", Since: time.Now().Add(-time.Second)}
	o.mu.Lock()
	o.pending[task.codexTaskKey] = task
	o.mu.Unlock()
	history := []codexObservedTurn{{ID: "known", Status: "completed"}}
	o.applyHistory([]codexTask{task}, history, r.cfg.Projects[0].Path, false)
	if s := r.codexObservationStatus(); s["pending"] != 1 || s["reason"] != "completion_time_unverified" {
		t.Fatal("unknown timestamp treated as terminal")
	}
	o.retire([]codexTask{task})
	history[0].Completed = time.Now().Unix()
	o.applyHistory([]codexTask{task}, history, r.cfg.Projects[0].Path, false)
	if s := r.codexObservationStatus(); s["pending"] != 0 || s["reconciled"] != 0 {
		t.Fatal("late read resurrected a retired grant")
	}
	r.Shutdown()
	if provider.count() != 0 {
		t.Fatal("unverified task was delivered")
	}
}
