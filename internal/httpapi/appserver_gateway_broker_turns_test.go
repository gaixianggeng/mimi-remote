package httpapi

import (
	"fmt"
	"testing"

	"github.com/gorilla/websocket"
)

func trackBrokerTurn(t *testing.T, broker *codexGatewayBroker, requestID int, method string) {
	t.Helper()
	payload := fmt.Sprintf(`{"id":%d,"method":%q,"params":{"threadId":"thread-1"}}`, requestID, method)
	if _, err := broker.trackClientFrameForward(websocket.TextMessage, []byte(payload)); err != nil {
		t.Fatalf("tracking %s: %v", method, err)
	}
}

func TestBrokerTurnRejectionKeepsSiblingAttempt(t *testing.T) {
	broker := &codexGatewayBroker{}
	trackBrokerTurn(t, broker, 1, "turn/start")
	trackBrokerTurn(t, broker, 2, "turn/start")
	broker.observeTurnResponse(websocket.TextMessage, []byte(`{"id":2,"error":{"code":-32602,"message":"invalid params"}}`))
	if len(broker.startingTurns) != 1 || broker.startingTurns["1"] == nil {
		t.Fatalf("rejection changed a different attempt: %v", broker.startingTurns)
	}
}

func TestBrokerTurnReceiptDoesNotReviveAlreadyCompletedTurn(t *testing.T) {
	_, router := brokerTestServer(t, "ws://unused", true)
	broker := &codexGatewayBroker{router: router, policy: newAppServerGatewayPolicy(router, "codex")}
	trackBrokerTurn(t, broker, 1, "turn/start")
	broker.observeLifecycle(websocket.TextMessage, []byte(brokerTurnStartedFrame))
	broker.observeLifecycle(websocket.TextMessage, []byte(brokerTurnDoneFrame))
	broker.observeLifecycle(websocket.TextMessage, []byte(
		`{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-2","status":"inProgress"}}}`,
	))
	broker.observeTurnResponse(websocket.TextMessage, []byte(
		`{"id":1,"result":{"turn":{"id":"turn-1","status":"inProgress","items":[]}}}`,
	))
	if len(broker.startingTurns) != 0 || len(broker.activeTurns) != 1 {
		t.Fatalf("late start receipt changed work ownership: starts=%v active=%v", broker.startingTurns, broker.activeTurns)
	}
	if _, active := broker.activeTurns[brokerTurnKey{threadID: "thread-1", turnID: "turn-2"}]; !active {
		t.Fatal("late start receipt replaced the newer turn")
	}
}

func TestBrokerEarlierTurnCompletionKeepsAcknowledgedNewTurn(t *testing.T) {
	_, router := brokerTestServer(t, "ws://unused", true)
	broker := &codexGatewayBroker{router: router, policy: newAppServerGatewayPolicy(router, "codex")}
	broker.observeLifecycle(websocket.TextMessage, []byte(brokerTurnStartedFrame))
	trackBrokerTurn(t, broker, 1, "turn/start")
	broker.observeTurnResponse(websocket.TextMessage, []byte(
		`{"id":1,"result":{"turn":{"id":"turn-2","status":"inProgress","items":[]}}}`,
	))
	broker.observeLifecycle(websocket.TextMessage, []byte(brokerTurnDoneFrame))
	if _, active := broker.activeTurns[brokerTurnKey{threadID: "thread-1", turnID: "turn-2"}]; !active {
		t.Fatal("old completion removed the new turn")
	}
}

func TestBrokerResumeReceiptDoesNotOverwriteObservedCompletion(t *testing.T) {
	_, router := brokerTestServer(t, "ws://unused", true)
	broker := &codexGatewayBroker{router: router, policy: newAppServerGatewayPolicy(router, "codex")}
	broker.observeLifecycle(websocket.TextMessage, []byte(brokerTurnStartedFrame))
	trackBrokerTurn(t, broker, 1, "thread/resume")
	broker.observeLifecycle(websocket.TextMessage, []byte(brokerTurnDoneFrame))
	broker.observeTurnResponse(websocket.TextMessage, []byte(
		`{"id":1,"result":{"thread":{"id":"thread-1","status":{"type":"active"}}}}`,
	))
	if broker.threadNeedsSubscriptionLocked("thread-1") {
		t.Fatal("out-of-date resume snapshot restored a completed turn")
	}
}
