package httpapi

import (
	"net/http"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/harnessclient"
	"github.com/gorilla/websocket"
)

func TestHarnessNativeRespondSettledWhileAuthorizingDoesNotSend(t *testing.T) {
	checkHarnessNativeCancelDuringResponse(t, true, harnessNativeRespondOutcomeSettled, 0)
}

func TestHarnessNativeRespondAcceptedAfterInFlightCancel(t *testing.T) {
	checkHarnessNativeCancelDuringResponse(t, false, harnessNativeRespondOutcomeAccepted, 1)
}

func checkHarnessNativeCancelDuringResponse(t *testing.T, beforeSubmit bool, expectedOutcome string, expectedCalls int) {
	t.Helper()
	stub := newHarnessNativeStreamStub(t)
	authorizing := make(chan struct{})
	cancelEvent := make(chan struct{})
	resumeAuthorization := make(chan struct{})
	var resumeOnce sync.Once
	resume := func() { resumeOnce.Do(func() { close(resumeAuthorization) }) }
	defer resume()

	var listCalls atomic.Int32
	stub.beforeRPCReply = func(req *http.Request) {
		if beforeSubmit && req.URL.Path == "/api/session/list" && listCalls.Add(1) == 2 ||
			!beforeSubmit && req.URL.Path == "/api/$events/result" {
			close(authorizing)
			select {
			case <-resumeAuthorization:
			case <-req.Context().Done():
			}
		}
	}
	stub.muxOpen = func(conn *websocket.Conn, open map[string]any) {
		id := open["streamId"].(string)
		h03SendUpstream(t, conn, id, map[string]any{"type": "ready", "clientId": "client-a"})
		h03SendUpstream(t, conn, id, h03Approval("session-a", "event-a"))
		select {
		case <-cancelEvent:
		case <-t.Context().Done():
			return
		}
		h03SendUpstream(t, conn, id, map[string]any{"type": "cancel", "eventId": "event-a"})
		_, _, _ = conn.ReadMessage()
	}
	url, cwd, router := harnessNativeSessionLimitFixture(t, stub, 1)
	t.Cleanup(router.Shutdown)
	stub.mu.Lock()
	stub.sessions = []harnessclient.SessionSummary{harnessNativeFixtureSession("session-a", cwd)}
	stub.mu.Unlock()

	conn := dialHarnessNativeStream(t, url)
	h03Open(t, conn, "events", harnessclient.EndpointEvents, "")
	_ = h03Value(t, readHarnessNativeFrame(t, conn))
	if item := h03Value(t, readHarnessNativeFrame(t, conn)); item["eventId"] != "event-a" {
		t.Fatalf("expected initial interaction, got %v", item)
	}
	sendHarnessNativeFrame(t, conn, map[string]any{
		"type": "respond", "eventId": "event-a", "outcome": map[string]any{"kind": "result", "value": "rejected"},
	})
	awaitHarnessNativeSignal(t, authorizing, "应答没有进入目录校验")
	close(cancelEvent)
	if item := h03Value(t, readHarnessNativeFrame(t, conn)); item["type"] != "cancel" || item["eventId"] != "event-a" {
		t.Fatalf("expected terminal event before releasing the directory reply, got %v", item)
	}
	resume()

	ack := h03RespondAck(t, readHarnessNativeFrame(t, conn), "event-a")
	h03RespondOutcome(t, ack, expectedOutcome)
	calls := 0
	for _, method := range stub.recordedRPCs() {
		if method == harnessclient.EndpointEventsResult {
			calls++
		}
	}
	if calls != expectedCalls {
		t.Fatalf("sent %d response RPCs, want %d", calls, expectedCalls)
	}
}

func TestHarnessNativeOldClaimCannotSettleReplayedInteraction(t *testing.T) {
	registry := newHarnessNativeInteractionRegistry()
	registry.deliver(h03Interaction("event"))
	original, _, err := registry.claim("event", 1)
	if err != nil {
		t.Fatal(err)
	}
	registry.cancelDelivered("event")
	if result, current := registry.confirmClaim(original); !current || result != harnessNativeClaimSettled {
		t.Fatalf("cancelled original claim not recognized: result=%v current=%v", result, current)
	}
	if !registry.settle(original) {
		t.Fatal("explicit upstream acceptance must remain observable after a cancellation for this claim")
	}

	registry.mu.Lock()
	delete(registry.terminal, "event") // Expiry or bounded eviction permits a later delivery.
	registry.mu.Unlock()
	registry.deliver(h03Interaction("event"))
	replayed, _, err := registry.claim("event", 1)
	if err != nil {
		t.Fatal(err)
	}
	registry.release(original)
	if registry.settle(original) {
		t.Fatal("old settlement replaced a newer interaction")
	}
	if result, current := registry.confirmClaim(replayed); !current || result != harnessNativeClaimAccepted {
		t.Fatalf("original claim changed replacement: result=%v current=%v", result, current)
	}
}

// The current client ID alone cannot distinguish a retired events binding.
func TestHarnessNativeRetiredBindingReleasesExactResponseClaim(t *testing.T) {
	registry := newHarnessNativeInteractionRegistry()
	registry.deliver(h03Interaction("event"))
	claimed, _, err := registry.claim("event", 1)
	if err != nil {
		t.Fatal(err)
	}
	oldEvents := &harnessNativeWSStream{streamID: "events"}
	newEvents := &harnessNativeWSStream{streamID: "events"}
	conn := &harnessNativeStreamConn{
		clientID: "same-client-id", eventsStreamID: "events",
		streams: map[string]*harnessNativeWSStream{"events": newEvents}, registry: registry,
	}
	if conn.canSubmitResponse(t.Context(), claimed, "same-client-id", oldEvents) {
		t.Fatal("retired events binding can still submit")
	}
	if _, result, err := registry.claim("event", 1); err != nil || result != harnessNativeClaimAccepted {
		t.Fatalf("retirement must release the unsent claim: result=%v err=%v", result, err)
	}
}
