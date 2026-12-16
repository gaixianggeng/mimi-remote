package httpapi

import (
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func trackQueueForTest(t *testing.T, broker *codexGatewayBroker, id int, clientID string) func() {
	t.Helper()
	payload := []byte(fmt.Sprintf(`{"id":%d,"method":"thread/queue/add","params":{"threadId":"thread-1","clientUserMessageId":%q}}`, id, clientID))
	rollback, policyErr := broker.trackClientFrameForward(websocket.TextMessage, payload)
	if policyErr != nil || rollback == nil {
		t.Fatalf("queue request id=%d was not registered: %v", id, policyErr)
	}
	return rollback
}

func TestBrokerLaterQueueRejectionKeepsEarlierAcceptedMessage(t *testing.T) {
	b := &codexGatewayBroker{}
	trackQueueForTest(t, b, 1, "first")
	b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":1,"result":{"queuedSubmission":{"id":"queued-first","clientUserMessageId":"first"}}}`))
	trackQueueForTest(t, b, 2, "second")
	b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":2,"error":{"code":-1,"message":"queue rejected"}}`))

	if reason := b.sweepCloseReason(time.Now()); reason != "" {
		t.Fatalf("later rejection retired a broker with an earlier accepted message: %s", reason)
	}
	if len(b.queuedTurns) != 1 || len(b.queuedAttempts) != 0 {
		t.Fatalf("queued messages=%d pending attempts=%d", len(b.queuedTurns), len(b.queuedAttempts))
	}
}

func TestBrokerQueueAckKeepsLogicalMessageSeparateFromRPCID(t *testing.T) {
	b := &codexGatewayBroker{}
	oldRollback := trackQueueForTest(t, b, 1, "first")
	b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":1,"result":{}}`))
	trackQueueForTest(t, b, 1, "second")
	oldRollback()
	if len(b.queuedAttempts) != 1 {
		t.Fatal("old write rollback removed a new attempt with reused RPC ID")
	}
	b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":1,"error":{"code":-1,"message":"queue rejected"}}`))
	if _, ok := b.queuedTurns[brokerQueuedMessageKey{threadID: "thread-1", clientID: "first"}]; !ok {
		t.Fatal("RPC ID reuse discarded accepted logical message")
	}
	if len(b.queuedTurns) != 1 || len(b.queuedAttempts) != 0 {
		t.Fatalf("queued messages=%d pending attempts=%d", len(b.queuedTurns), len(b.queuedAttempts))
	}
}

func TestBrokerQueueConcurrentAttemptsAndEarlyTurnEvent(t *testing.T) {
	b := &codexGatewayBroker{activeTurns: map[brokerTurnKey]struct{}{}}
	rollback := trackQueueForTest(t, b, 1, "same")
	trackQueueForTest(t, b, 2, "same")
	rollback()
	if len(b.queuedTurns) != 1 || len(b.queuedAttempts) != 1 {
		t.Fatalf("queued messages=%d pending attempts=%d", len(b.queuedTurns), len(b.queuedAttempts))
	}
	b.observeLifecycle(websocket.TextMessage, []byte(`{"method":"item/started","params":{"threadId":"thread-1","item":{"type":"userMessage","clientId":"same"}}}`))
	if active := b.threadHasActiveTurnLocked("thread-1"); !active || len(b.queuedTurns) != 0 {
		t.Fatal("starting the logical message must transfer its hold into active work")
	}
	trackQueueForTest(t, b, 3, "same")
	b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":2,"result":{}}`))
	b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":3,"error":{"code":-1,"message":"queue rejected"}}`))
	if len(b.queuedTurns) != 0 || len(b.queuedAttempts) != 0 {
		t.Fatalf("late receipt resurrected started logical message: messages=%d attempts=%d", len(b.queuedTurns), len(b.queuedAttempts))
	}
}

func TestBrokerQueueTrackingRejectsOverflowWithoutDroppingAcceptedMessages(t *testing.T) {
	b := &codexGatewayBroker{activeTurns: map[brokerTurnKey]struct{}{}}
	for id := 1; id <= appServerGatewayPendingClientRequestMax; id++ {
		trackQueueForTest(t, b, id, fmt.Sprintf("message-%d", id))
		b.observeQueuedResponse(websocket.TextMessage, []byte(fmt.Sprintf(`{"id":%d,"result":{}}`, id)))
	}
	overflowID := appServerGatewayPendingClientRequestMax + 1
	payload := []byte(fmt.Sprintf(`{"id":%d,"method":"thread/queue/add","params":{"threadId":"thread-1","clientUserMessageId":"overflow"}}`, overflowID))
	rollback, policyErr := b.trackClientFrameForward(websocket.TextMessage, payload)
	if rollback != nil || policyErr == nil || len(b.queuedTurns) != appServerGatewayPendingClientRequestMax {
		t.Fatalf("expected bounded overflow error without eviction: queued=%d error=%v", len(b.queuedTurns), policyErr)
	}
	event := []byte(`{"method":"item/started","params":{"threadId":"thread-1","item":{"type":"userMessage","clientId":"message-1"}}}`)
	var frame appServerGatewayFrame
	if err := json.Unmarshal(event, &frame); err != nil {
		t.Fatal(err)
	}
	b.observeQueuedTurn(&frame)
	trackQueueForTest(t, b, overflowID, "overflow")
}

func TestBrokerQueueOverflowReleasesUnforwardedRPCID(t *testing.T) {
	up := newBrokerUpstream(t)
	server, router := brokerTestServer(t, up.url, true)
	client := brokerDial(t, server, brokerTestSession)
	upstream := up.accept(t)
	broker := waitForBroker(t, router, brokerTestSession, true)
	for id := 1; id <= appServerGatewayPendingClientRequestMax; id++ {
		trackQueueForTest(t, broker, id, fmt.Sprintf("accepted-%d", id))
		broker.observeQueuedResponse(websocket.TextMessage, []byte(fmt.Sprintf(`{"id":%d,"result":{}}`, id)))
	}

	request := []byte(`{"id":10,"method":"thread/queue/add","params":{"threadId":"thread-1","clientUserMessageId":"new","input":[{"type":"text","text":"test"}]}}`)
	if err := client.WriteMessage(websocket.TextMessage, request); err != nil {
		t.Fatal(err)
	}
	_ = client.SetReadDeadline(time.Now().Add(3 * time.Second))
	var response appServerGatewayFrame
	if err := client.ReadJSON(&response); err != nil {
		t.Fatal(err)
	}
	if response.ID == nil || string(*response.ID) != "10" || len(response.Error) == 0 {
		t.Fatalf("expected immediate overflow response: %+v", response)
	}

	up.emit(t, upstream, `{"method":"item/started","params":{"threadId":"thread-1","item":{"type":"userMessage","clientId":"accepted-1"}}}`)
	readFrameWithMethod(t, client, "item/started", time.Second)
	// Once the upstream event frees a reservation, the exact ID is available
	// again because the previous request was rejected before forwarding.
	if err := client.WriteMessage(websocket.TextMessage, request); err != nil {
		t.Fatal(err)
	}
	up.waitForUpstreamFrame(t, func(p []byte) bool {
		var frame appServerGatewayFrame
		return json.Unmarshal(p, &frame) == nil &&
			frame.Method == "thread/queue/add" && frame.ID != nil && string(*frame.ID) == "10"
	}, time.Second)
}

func TestBrokerOnlyNotifiesLastQueuedTurnInSameThread(t *testing.T) {
	b := &codexGatewayBroker{}
	router := &Router{codexBrokers: map[string]*codexGatewayBroker{"a": b, "b": {}}}
	trackQueueForTest(t, b, 1, "last")
	b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":1,"result":{}}`))
	var frame appServerGatewayFrame
	if err := json.Unmarshal([]byte(`{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"first"}}}`), &frame); err != nil {
		t.Fatal(err)
	}
	trackQueueForTest(t, b, 2, "unconfirmed")
	if !router.hasFollowingTurn(&frame, "thread-1", "first") || router.hasFollowingTurn(&frame, "thread-2", "other") {
		t.Fatal("queue must suppress only the same thread")
	}
	if err := json.Unmarshal([]byte(`{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"second","items":[{"type":"userMessage","clientId":"last"}]}}}`), &frame); err != nil {
		t.Fatal(err)
	}
	if router.hasFollowingTurn(&frame, "thread-1", "second") {
		t.Fatal("the last turn itself is no longer queued")
	}
	if len(b.queuedTurns) != 2 {
		t.Fatal("notification filtering mutated the broker queue")
	}
	router.codexBrokers["b"].activateTurnLocked("thread-1", "next")
	if !router.hasFollowingTurn(&frame, "thread-1", "second") {
		t.Fatal("another connection is already running the next turn")
	}
}

func TestBrokerLaggingConnectionDoesNotSuppressFinalResult(t *testing.T) {
	provider := newFakePushProvider(t)
	server, router := pushTestFixture(t, "ws://unused", provider.server.URL)
	registerPushDeviceWithFields(t, server, "device-current", map[string]any{"terminal_only": true})
	slow, fast := &codexGatewayBroker{}, &codexGatewayBroker{}
	slow.activateTurnLocked("thread-1", "first")
	trackQueueForTest(t, fast, 1, "last")
	fast.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":1,"result":{}}`))
	router.codexBrokers = map[string]*codexGatewayBroker{"fast": fast, "slow": slow}
	defer func() { router.codexBrokers = nil }()

	finish := func(turnID string) bool {
		t.Helper()
		frame := &appServerGatewayFrame{
			Method: "turn/completed",
			Params: json.RawMessage(fmt.Sprintf(`{"threadId":"thread-1","turn":{"id":%q,"status":"completed"}}`, turnID)),
		}
		message, ok := terminalMessageFromFrame(frame)
		if !ok {
			t.Fatal("无效的终态事件")
		}
		message.Runtime = "codex"
		message.Intermediate = router.hasFollowingTurn(frame, message.ThreadID, turnID)
		return router.push.PrepareMessage(message) != nil
	}

	if finish("first") {
		t.Fatal("仍有已确认的排队消息，不应发送中间结果")
	}
	fast.observeQueuedTurn(&appServerGatewayFrame{
		Method: "item/started",
		Params: json.RawMessage(`{"threadId":"thread-1","turnId":"second","item":{"type":"userMessage","clientId":"last"}}`),
	})
	if !finish("second") {
		t.Fatal("慢连接还停留在已结束的上一轮，不应吞掉最后一轮的通知")
	}
	if finish("first") || finish("second") {
		t.Fatal("另一连接重播完成事件时不应重复通知")
	}
}
