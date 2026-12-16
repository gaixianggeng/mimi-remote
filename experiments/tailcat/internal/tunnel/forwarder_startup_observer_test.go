package tunnel

import (
	"context"
	"errors"
	"strings"
	"testing"
)

func TestStartupProbeObserverClassifiesRelayUnreachableBeforeDERPConnects(t *testing.T) {
	observer := &startupProbeObserver{}
	observer.logf("derphttp.Client.Connect: connecting to derp-%d (%s)", 1, "1")
	observer.stop()

	err := observer.classify(context.DeadlineExceeded)
	var pingErr *StartupPingError
	if !errors.As(err, &pingErr) {
		t.Fatalf("expected *StartupPingError, got %T (%v)", err, err)
	}
	if pingErr.Kind != StartupFailureRelayUnreachable {
		t.Fatalf("expected %q, got %q", StartupFailureRelayUnreachable, pingErr.Kind)
	}
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected error to unwrap context.DeadlineExceeded, got %v", err)
	}
	if !strings.Contains(err.Error(), string(StartupFailureRelayUnreachable)) {
		t.Fatalf("expected error message to carry relay_unreachable marker: %q", err.Error())
	}
}

func TestStartupProbeObserverClassifiesPeerUnreachableAfterDERPConnects(t *testing.T) {
	observer := &startupProbeObserver{}
	observer.logf("magicsock: derp-%d connected; connGen=%v", 1, 1)
	observer.stop()

	err := observer.classify(context.DeadlineExceeded)
	var pingErr *StartupPingError
	if !errors.As(err, &pingErr) {
		t.Fatalf("expected *StartupPingError, got %T (%v)", err, err)
	}
	if pingErr.Kind != StartupFailurePeerUnreachable {
		t.Fatalf("expected %q, got %q", StartupFailurePeerUnreachable, pingErr.Kind)
	}
	if !strings.Contains(err.Error(), string(StartupFailurePeerUnreachable)) {
		t.Fatalf("expected error message to carry peer_unreachable marker: %q", err.Error())
	}
}

func TestStartupProbeObserverClassifiesPeerUnknownAsPeerUnreachable(t *testing.T) {
	observer := &startupProbeObserver{}
	observer.logf("magicsock: derp-%d does not know about peer %s, removing route", 1, "[niKI/]")

	err := observer.classify(context.DeadlineExceeded)
	var pingErr *StartupPingError
	if !errors.As(err, &pingErr) {
		t.Fatalf("expected *StartupPingError, got %T (%v)", err, err)
	}
	if pingErr.Kind != StartupFailurePeerUnreachable {
		t.Fatalf("expected %q, got %q", StartupFailurePeerUnreachable, pingErr.Kind)
	}
}

func TestStartupProbeObserverIgnoresLogsAfterStopAndPreservesCancellation(t *testing.T) {
	observer := &startupProbeObserver{}
	observer.stop()
	observer.logf("magicsock: derp-%d connected; connGen=%v", 1, 1)

	err := observer.classify(context.DeadlineExceeded)
	var pingErr *StartupPingError
	if !errors.As(err, &pingErr) || pingErr.Kind != StartupFailureRelayUnreachable {
		t.Fatalf("expected stopped observer to ignore late logs and stay relay_unreachable, got %v", err)
	}

	canceledErr := observer.classify(context.Canceled)
	if errors.As(canceledErr, &pingErr) {
		t.Fatalf("expected cancellation not to be wrapped as StartupPingError, got %v", canceledErr)
	}
	if !errors.Is(canceledErr, context.Canceled) {
		t.Fatalf("expected canceledErr to unwrap context.Canceled, got %v", canceledErr)
	}
}
