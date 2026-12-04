package httpapi

import (
	"net/http"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
	"github.com/gorilla/websocket"
)

func TestLiveActivityKeepsTurnIdentityAcrossConnections(t *testing.T) {
	const startA = `{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-a"}}}`
	const completeA = `{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-a","status":"completed"}}}`
	const failA = `{"method":"error","params":{"threadId":"thread-1","turnId":"turn-a","willRetry":false}}`
	const startB = `{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-b"}}}`
	const waitingB = `{"method":"thread/status/changed","params":{"threadId":"thread-1","status":{"type":"active","activeFlags":["waitingOnApproval"]}}}`
	cases := []struct {
		name    string
		first   []string
		delayed string
		want    string
	}{
		{"duplicate start after completion", []string{startA, completeA}, startA, pushbridge.LiveActivityStatusCompleted},
		{"old completion while new turn waits", []string{startA, completeA, startB, waitingB}, completeA, pushbridge.LiveActivityStatusNeedsYou},
		{"old error after new turn starts", []string{startA, startB, waitingB}, failA, pushbridge.LiveActivityStatusNeedsYou},
		{"completion without its start", nil, completeA, pushbridge.LiveActivityStatusCompleted},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			provider := newFakePushProvider(t)
			server, router := pushTestFixture(t, "ws://unused", provider.server.URL)
			primary, delayed := newAppServerGatewayPolicy(router, "codex"), newAppServerGatewayPolicy(router, "codex")
			send := func(policy *appServerGatewayPolicy, frame string) {
				t.Helper()
				if _, forward, err := policy.observeUpstreamFrame(websocket.TextMessage, []byte(frame)); err != nil || !forward {
					t.Fatalf("turn event rejected: forward=%v error=%v", forward, err)
				}
			}
			for _, frame := range tc.first {
				send(primary, frame)
			}
			send(delayed, tc.delayed)
			registerPushDevice(t, server, "device-1")
			if status, _ := pushJSONRequest(t, server, http.MethodPost, "/api/push/live-activities",
				liveActivityRegistration("device-1", "update", "mpt1.1.update", "activity-1")); status != http.StatusOK {
				t.Fatalf("register activity ticket: status %d", status)
			}
			update := provider.waitFor(t, pushbridge.LiveActivityEventUpdate)
			got := update["content_state"].(map[string]any)["status"]
			if got != tc.want {
				t.Fatalf("activity status = %v, want %s", got, tc.want)
			}
		})
	}
}
