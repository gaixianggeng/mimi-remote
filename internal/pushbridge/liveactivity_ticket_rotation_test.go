package pushbridge

import (
	"context"
	"errors"
	"testing"
)

func TestLiveActivityOldTicketFailureDoesNotBackoffReplacement(t *testing.T) {
	h := newLAHarness(t, "device-1")
	var queued []func(context.Context)
	h.engine.dispatch = func(delivery func(context.Context)) { queued = append(queued, delivery) }
	h.respond = func(n LiveActivityNotification) error {
		if n.Ticket == "old-ticket" {
			return errors.New("temporary service failure")
		}
		return nil
	}

	h.register("device-1", ActivityTicketUpdate, "old-ticket", "old-activity")
	h.engine.TurnStarted("codex", "thread-1", "turn-1")
	h.register("device-1", ActivityTicketUpdate, "new-ticket", "new-activity")
	if len(queued) != 1 {
		t.Fatalf("registration should serialize dispatch, got %d jobs", len(queued))
	}

	queued[0](context.Background())
	if len(queued) != 2 {
		t.Fatalf("expected replacement ticket to update immediately, got %d jobs", len(queued))
	}
	queued[1](context.Background())
	if n := h.last(); n.Ticket != "new-ticket" {
		t.Fatalf("expected replacement ticket")
	}
}
