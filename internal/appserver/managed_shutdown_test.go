package appserver

import (
	"context"
	"errors"
	"testing"
)

func TestManagedShutdownRepeatCannotReportExitBeforeProcessReaps(t *testing.T) {
	process := &ManagedWebSocketProcess{
		doneCh: make(chan struct{}),
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if err := process.Shutdown(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("first caller: want canceled while process is unreaped, got %v", err)
	}
	select {
	case <-process.Done():
		t.Fatal("fixture unexpectedly reaped the process")
	default:
	}
	if err := process.Shutdown(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("second caller: want canceled while process is unreaped, got %v", err)
	}
	close(process.doneCh)
	if err := process.Shutdown(t.Context()); err != nil {
		t.Fatalf("a later caller should observe the completed shutdown: %v", err)
	}
}
