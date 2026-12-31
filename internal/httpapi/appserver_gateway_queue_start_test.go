package httpapi

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func TestQueueStartRequiresExactAuthorizedSubmission(t *testing.T) {
	_, r, cwd := buildAppServerGatewayFixture(t, "", nil)
	scope, ok := r.gatewayScopeForPath(cwd)
	if !ok {
		t.Fatal("missing project scope")
	}
	for _, tc := range []struct {
		name, runtime string
		id            any
		allow         bool
	}{
		{"ok", "codex", "queued-one", true},
		{"missing", "codex", nil, false},
		{"blank", "codex", "  ", false},
		{"long", "codex", strings.Repeat("q", 257), false},
		{"padded", "codex", " queued-one", false},
		{"control", "codex", "queued\none", false},
		{"wrong-type", "codex", 12, false},
		{"unknown", "codex", "queued-one", false},
		{"readonly", "codex", "queued-one", false},
		{"push", "codex", "queued-one", false},
		{"blocked", "codex", "queued-one", false},
		{"other-scope", "codex", "queued-one", false},
		{"other-runtime", "claude", "queued-one", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newAppServerGatewayPolicy(r, tc.runtime)
			defer p.close()
			thread := appServerGatewayAllowedThread{
				id: tc.name, runtimeID: tc.runtime, cwd: cwd, scopeID: scope.id,
				readOnly: tc.name == "readonly", pushSeededOnly: tc.name == "push",
				directInputKnown: tc.name == "blocked",
			}
			if tc.name == "other-scope" {
				thread.scopeID = "moved"
			}
			if tc.name != "unknown" {
				p.allowThread(thread)
			}
			params := map[string]any{"threadId": tc.name, "unused": true, "model": "other"}
			if tc.id != nil {
				params["queuedSubmissionId"] = tc.id
			}
			frame, err := json.Marshal(map[string]any{"id": 1, "method": "thread/queue/start", "params": params})
			if err != nil {
				t.Fatal(err)
			}
			out, rejected := p.validateClientFrame(websocket.TextMessage, frame)
			if (rejected == nil) != tc.allow {
				t.Fatalf("expected allow=%v, rejected=%v", tc.allow, rejected)
			}
			if tc.allow {
				got := decodeGatewayParamsForTest(t, out)
				if len(got) != 2 || got["threadId"] != tc.name || got["queuedSubmissionId"] != tc.id {
					t.Fatal("queue start must not forward extra settings")
				}
			}
		})
	}
}

func TestBrokerQueueStartTracksTurnAndDoesNotReviveCompletedTurn(t *testing.T) {
	for _, early := range []bool{true, false} {
		b := &codexGatewayBroker{}
		rollback, err := b.trackClientFrameForward(websocket.TextMessage, []byte(`{"id":2,"method":"thread/queue/start","params":{"threadId":"one","queuedSubmissionId":"selected"}}`))
		if err != nil || rollback == nil || len(b.startingTurns) != 1 {
			t.Fatal("queue start was not tracked")
		}
		if early {
			b.observeTurnEventLocked("one", "new", true)
		}
		b.observeTurnResponse(websocket.TextMessage, []byte(`{"id":2,"result":{"turn":{"id":"new","status":"inProgress"}}}`))
		_, active := b.activeTurns[brokerTurnKey{threadID: "one", turnID: "new"}]
		if active == early || len(b.startingTurns) != 0 {
			t.Fatalf("active=%v early terminal event=%v", active, early)
		}
	}
}
