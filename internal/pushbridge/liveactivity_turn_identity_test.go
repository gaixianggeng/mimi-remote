package pushbridge

import (
	"testing"
	"time"
)

func TestActivityTrackerTurnIdentityCompatibility(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	tracker := newActivityTracker()

	tracker.TurnStarted("codex", "thread", "same-id", now)
	tracker.TurnStarted("claude", "thread", "same-id", now)
	tracker.ThreadStatus("codex", "thread", "idle", false, now.Add(time.Second))
	if summary := tracker.Summary(now.Add(time.Second)); summary.State.RunningCount != 1 {
		t.Fatalf("expected only the Claude turn to remain active: %+v", summary)
	}

	if !tracker.TurnEnded("codex", "thread", "same-id", LiveActivityStatusFailed, now.Add(2*time.Second)) {
		t.Fatal("the known turn's terminal result should still refine an unscoped idle observation")
	}
	if tracker.TurnStarted("codex", "thread", "same-id", now.Add(3*time.Second)) {
		t.Fatal("the retired Codex turn should not restart")
	}
	if !tracker.TurnEnded("claude", "thread", "same-id", LiveActivityStatusCompleted, now.Add(4*time.Second)) {
		t.Fatal("the identically named Claude turn should still complete")
	}
}
