package pushbridge

import (
	"context"
	"testing"
)

func TestLiveActivityOldDeliveryDoesNotReleaseNewRegistration(t *testing.T) {
	h := newLAHarness(t, "device-1")
	var queued []func(context.Context)
	h.engine.dispatch = func(delivery func(context.Context)) { queued = append(queued, delivery) }

	h.register("device-1", ActivityTicketUpdate, "old-ticket", "old-activity")
	h.engine.TurnStarted("codex", "thread-1", "turn-1")
	if len(queued) != 1 {
		t.Fatalf("expected an update for the old registration, got %d", len(queued))
	}

	h.engine.RemoveDevice("device-1")
	h.register("device-1", ActivityTicketUpdate, "new-ticket", "new-activity")
	if len(queued) != 2 {
		t.Fatalf("expected an update for the new registration, got %d", len(queued))
	}

	queued[0](context.Background())
	if len(queued) != 2 {
		t.Fatalf("old completion scheduled overlapping work for the new registration: %d jobs", len(queued))
	}
	queued[1](context.Background())
	h.expectSends(2)
}
