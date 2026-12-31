package httpapi

import (
	"encoding/json"
	"net/http"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/harnessclient"
	"github.com/gorilla/websocket"
)

func TestHarnessNativeRetiredControlDoesNotWriteToReusedStreamID(t *testing.T) {
	stub := newHarnessNativeStreamStub(t)
	authorizing := make(chan struct{})
	resumeAuthorization := make(chan struct{})
	var resumeOnce sync.Once
	resume := func() { resumeOnce.Do(func() { close(resumeAuthorization) }) }
	defer resume()
	var listCalls atomic.Int32
	stub.beforeRPCReply = func(req *http.Request) {
		if req.URL.Path == "/api/session/list" && listCalls.Add(1) == 1 {
			close(authorizing)
			select {
			case <-resumeAuthorization:
			case <-req.Context().Done():
			}
		}
	}
	stub.muxOpen = func(conn *websocket.Conn, open map[string]any) {
		streamID := open["streamId"].(string)
		if open["endpoint"] == harnessclient.EndpointEvents {
			h03SendUpstream(t, conn, streamID, map[string]any{"type": "ready", "clientId": "client-a"})
			_, _, _ = conn.ReadMessage()
			return
		}
		h03SendUpstream(t, conn, streamID, map[string]any{
			"type": "baseline", "value": map[string]any{
				"queues": map[string]any{}, "jobs": map[string]any{}, "projections": map[string]any{},
			},
		})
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

	router.harnessNative.mu.Lock()
	var downstream *harnessNativeStreamConn
	for current := range router.harnessNative.connections {
		downstream = current
	}
	router.harnessNative.mu.Unlock()
	if downstream == nil {
		t.Fatal("expected a registered relay connection")
	}

	upstream, err := router.harnessNativeClientFor(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	const streamID = "control"
	retired := &harnessNativeWSStream{streamID: streamID, endpoint: harnessNativeEndpointSessionControl}
	downstream.mu.Lock()
	downstream.streams[streamID] = retired
	downstream.mu.Unlock()

	// Run the already-dispatched old frame with a completion barrier. Cancel
	// and reopen use the normal WebSocket commands while authorization waits.
	oldFrameDone := make(chan struct{})
	go func() {
		defer close(oldFrameDone)
		downstream.forwardControlFrame(t.Context(), upstream, retired, harnessclient.StreamValue{
			Raw: json.RawMessage(`{"type":"baseline","value":{"queues":{"session-a":[]},"jobs":{},"projections":{}}}`),
		})
	}()
	awaitHarnessNativeSignal(t, authorizing, "旧流未进入目录校验")
	sendHarnessNativeFrame(t, conn, map[string]any{"type": "cancel", "streamId": streamID})
	if frame := readHarnessNativeFrame(t, conn); frame["type"] != harnessclient.CarrierEnd || frame["streamId"] != streamID {
		t.Fatalf("retired stream didn't end: %v", frame)
	}
	h03Open(t, conn, streamID, harnessNativeEndpointSessionControl, "")
	if item := h03Value(t, readHarnessNativeFrame(t, conn)); item["type"] != "baseline" {
		t.Fatalf("replacement stream didn't open: %v", item)
	}
	resume()
	awaitHarnessNativeSignal(t, oldFrameDone, "旧流目录校验未结束")
	sendHarnessNativeFrame(t, conn, map[string]any{"type": "cancel", "streamId": streamID})
	if frame := readHarnessNativeFrame(t, conn); frame["type"] != harnessclient.CarrierEnd || frame["streamId"] != streamID {
		t.Fatalf("retired stream wrote after its end: %v", frame)
	}
}
