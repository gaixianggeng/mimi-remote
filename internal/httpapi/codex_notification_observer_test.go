package httpapi

import (
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
	"github.com/gorilla/websocket"
)

func TestAutomaticCodexBrokerLateRegistrationAndDetach(t *testing.T) {
	up := newBrokerUpstream(t)
	provider := newFakePushProvider(t)
	server, router := pushTestFixtureWith(t, up.url, provider.server.URL, pushFixtureOptions{
		seedThread: true,
		customize:  func(c *config.Config) { c.AppServer = config.AppServerConfig{Transport: "ssh", SSHTarget: up.url} },
	})
	client := brokerDial(t, server, brokerTestSession)
	conn := up.accept(t)
	up.emit(t, conn, brokerTurnStartedFrame)
	readFrameWithMethod(t, client, "turn/started", time.Second)
	registerPushDeviceWithFields(t, server, "test-device", map[string]any{"terminal_only": true})
	_ = client.Close()
	if !router.codexGatewayBrokerEnabled() {
		t.Fatal("default policy did not prepare a broker for a late registration")
	}
	b := waitForBroker(t, router, brokerTestSession, true)
	deadline := time.Now().Add(time.Second)
	for b.currentSink() != nil && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if b.currentSink() != nil {
		t.Fatal("client still attached")
	}
	up.emit(t, conn, brokerTurnDoneFrame)
	provider.waitFor(t, pushbridge.EventTurnCompleted)
	waitForBroker(t, router, brokerTestSession, false)
}

func TestCodexUnknownErrorWaitsForAuthoritativeCompletion(t *testing.T) {
	provider := newFakePushProvider(t)
	server, router := pushTestFixture(t, "ws://unused", provider.server.URL)
	registerPushDevice(t, server, "test-device")
	policy := newAppServerGatewayPolicy(router, "codex")
	defer policy.close()
	policy.observeUpstreamFrame(websocket.TextMessage, []byte(brokerTurnStartedFrame))
	policy.observeUpstreamFrame(websocket.TextMessage, []byte(`{"method":"error","params":{"threadId":"thread-1","turnId":"turn-1","willRetry":false}}`))
	if router.push.HasRecordedTurn("codex", "thread-1", "turn-1") {
		t.Fatal("a bare error consumed the completion")
	}
	policy.observeUpstreamFrame(websocket.TextMessage, []byte(brokerTurnDoneFrame))
	provider.waitFor(t, pushbridge.EventTurnCompleted)
}

func TestCodexSubagentResultDoesNotNotify(t *testing.T) {
	provider := newFakePushProvider(t)
	server, router := pushTestFixture(t, "ws://unused", provider.server.URL)
	registerPushDevice(t, server, "test-device")
	router.allowGatewayThread(appServerGatewayAllowedThread{id: "child", runtimeID: "codex", cwd: router.cfg.Projects[0].Path, scopeID: "demo", readOnlySubagent: true, readOnly: true})
	policy := newAppServerGatewayPolicy(router, "codex")
	defer policy.close()
	policy.observeUpstreamFrame(websocket.TextMessage, []byte(`{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"sub-turn","status":"completed"}}}`))
	if router.push.HasRecordedTurn("codex", "child", "sub-turn") {
		t.Fatal("subagent terminal event was promoted to a main task")
	}
}

func brokerFlag(enabled bool) *bool { return &enabled }

func TestAutomaticCodexBrokerRequiresReceiverAndProtectsActiveSlot(t *testing.T) {
	up := newBrokerUpstream(t)
	provider := newFakePushProvider(t)
	server, r := pushTestFixtureWith(t, up.url, provider.server.URL, pushFixtureOptions{seedThread: true, customize: func(c *config.Config) { c.AppServer.ApprovalBroker = nil }})
	client := brokerDial(t, server, brokerTestSession)
	conn := up.accept(t)
	up.emit(t, conn, brokerTurnStartedFrame)
	readFrameWithMethod(t, client, "turn/started", time.Second)
	_ = client.Close()
	waitForBroker(t, r, brokerTestSession, false)
	registerPushDevice(t, server, "test-device")
	b := &codexGatewayBroker{router: r, detachedAt: time.Now()}
	b.activateTurnLocked("thread-1", "turn-1")
	if oldestDetachedCodexBroker(map[string]*codexGatewayBroker{"busy": b}) != nil {
		t.Fatal("active turn eligible for eviction")
	}
	if reason := b.sweepCloseReason(time.Now()); reason != "" {
		t.Fatal("valid receiver lost observation")
	}
	if _, ok, err := r.push.Devices().Remove("test-device"); err != nil || !ok {
		t.Fatal("fixture registration missing")
	}
	if reason := b.sweepCloseReason(time.Now()); reason != "broker_no_recipients" {
		t.Fatal("orphaned observation did not stop")
	}
}

func TestCodexNotificationAmbiguousOrderingStaysPending(t *testing.T) {
	provider := newFakePushProvider(t)
	server, r := pushTestFixture(t, "ws://unused", provider.server.URL)
	registerPushDevice(t, server, "test-device")
	p := newAppServerGatewayPolicy(r, "codex")
	defer p.close()
	acceptCodexQueue(t, p, "same", true)
	p.observeUpstreamFrame(websocket.TextMessage, []byte(brokerTurnDoneFrame))
	if r.push.HasRecordedTurn("codex", "thread-1", "turn-1") {
		t.Fatal("uncertain queue consumed the only result")
	}
	p.observeUpstreamFrame(websocket.TextMessage, []byte(`{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed","items":[{"type":"userMessage","clientId":"same"}]}}}`))
	provider.waitFor(t, pushbridge.EventTurnCompleted)
}
