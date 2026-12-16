package httpapi

import (
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/harnessclient"
	"github.com/gorilla/websocket"
)

func TestHarnessNativeUpstreamEndAllowsImmediateFollowReuse(t *testing.T) {
	stub := newHarnessNativeStreamStub(t)
	var cwd string
	stub.muxOpen = func(conn *websocket.Conn, open map[string]any) {
		streamID := open["streamId"].(string)
		if open["endpoint"] == harnessclient.EndpointEvents {
			h03SendUpstream(t, conn, streamID, map[string]any{"type": "ready", "clientId": "client-a"})
		} else {
			h03SendUpstream(t, conn, streamID, map[string]any{
				"type": "snapshot", "header": map[string]any{"id": "session-a", "cwd": cwd},
				"records": []any{}, "cursor": 0,
			})
		}
		_, _, _ = conn.ReadMessage()
	}
	url, authorized, router := harnessNativeSessionLimitFixture(t, stub, 1)
	t.Cleanup(router.Shutdown)
	cwd = authorized
	stub.mu.Lock()
	stub.sessions = []harnessclient.SessionSummary{harnessNativeFixtureSession("session-a", cwd)}
	stub.mu.Unlock()

	client := dialHarnessNativeStream(t, url)
	h03Open(t, client, "events", harnessclient.EndpointEvents, "")
	_ = h03Value(t, readHarnessNativeFrame(t, client))

	router.harnessNative.mu.Lock()
	var downstream *harnessNativeStreamConn
	for current := range router.harnessNative.connections {
		downstream = current
	}
	router.harnessNative.mu.Unlock()
	if downstream == nil {
		t.Fatal("缺少已登记的移动端中继")
	}
	const streamID = "follow"
	ended := &harnessNativeWSStream{streamID: streamID, endpoint: harnessclient.MethodSessionFollow, sessionSlot: true}
	downstream.mu.Lock()
	if !router.harnessNative.acquireSession(1) {
		downstream.mu.Unlock()
		t.Fatal("缺少 follow 名额")
	}
	downstream.streams[streamID] = ended
	downstream.mu.Unlock()
	defer downstream.finishStream(ended)

	// 模拟 relay 写完上游 End 后暂未调度 defer。移动端收到 End 即可发起同 ID 的 follow。
	frame := harnessclient.StreamValue{Type: harnessclient.FrameCarrierEnd, CarrierType: harnessclient.CarrierEnd}
	if downstream.forwardFrame(t.Context(), nil, ended, frame, false) {
		t.Fatal("上游 End 应结束旧流")
	}
	if received := readHarnessNativeFrame(t, client); received["type"] != harnessclient.CarrierEnd || received["streamId"] != streamID {
		t.Fatalf("移动端应先收到旧流 End：%v", received)
	}
	sendHarnessNativeFollow(t, client, streamID, "session-a")
	reopened := readHarnessNativeFrame(t, client)
	if reopened["type"] != harnessclient.CarrierItem || h03Value(t, reopened)["type"] != "snapshot" {
		t.Fatalf("已收到 End 的 follow 应可立即复用 ID 与名额：%v", reopened)
	}

	// 旧 relay 的迟到清理不能摘除同 ID 的新流或释放新流名额。
	downstream.finishStream(ended)
	if got := activeHarnessNativeSessions(router); got != 1 {
		t.Fatalf("旧流清理后 follow 名额=%d，应仍属于新流", got)
	}
	sendHarnessNativeFrame(t, client, map[string]any{"type": "cancel", "streamId": streamID})
	if received := readHarnessNativeFrame(t, client); received["type"] != harnessclient.CarrierEnd {
		t.Fatalf("新流应仍可退订：%v", received)
	}
	if got := activeHarnessNativeSessions(router); got != 0 {
		t.Fatalf("取消新流后仍有 follow 名额=%d", got)
	}
}
