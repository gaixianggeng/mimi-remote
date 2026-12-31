package pushbridge

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func registerTerminal(t *testing.T, m *Manager, ticket, op string, previous Device) Device {
	t.Helper()
	d, err := m.RegisterV2(Device{
		ID: "phone", Platform: "ios", Ticket: ticket, TerminalOnly: true, ExpiresAt: time.Now().Add(25 * 24 * time.Hour),
	}, RegistrationChange{Proof: previous.Ticket, OperationID: op, Version: previous.Version})
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func completedMessage(id string) Message {
	return Message{Runtime: "codex", ThreadID: "thread", MessageID: "turn:" + id, Event: EventTurnCompleted}
}

func TestV2PausePersistsAndOnlyRotationRecovers(t *testing.T) {
	dir := t.TempDir()
	m, p := newTestManagerInDir(t, dir, true, "tablet")
	original := registerTerminal(t, m, "first", "initial", Device{})
	p.failFor["phone"] = ErrInvalidTicket
	m.PrepareMessage(completedMessage("first"))(t.Context())
	if len(p.events(EventTurnCompleted)) != 1 || m.DeliveryStats()["accepted"] != 1 || m.DeliveryStats()["paused"] != 1 {
		t.Fatal("one invalid recipient affected the other")
	}
	if d, status, err := m.Devices().Registration("phone", "first"); err != nil || status != "paused" || !d.Paused || !d.NeedsRefresh(time.Now()) {
		t.Fatal("missing immediate repair signal")
	}
	restarted, p2 := newTestManagerInDir(t, dir, true)
	if len(restarted.Devices().Active()) != 1 {
		t.Fatal("paused state lost at restart")
	}
	if _, err := restarted.RegisterV2(original, RegistrationChange{Proof: original.Ticket, OperationID: "retry", Version: original.Version}); !errors.Is(err, ErrRegistrationConflict) {
		t.Fatal("same ticket must not resume delivery")
	}
	during := time.Now()
	next := registerTerminal(t, restarted, "replacement", "recover", original)
	if next.Paused || next.Version <= original.Version || !next.ExpiresAt.After(time.Now().Add(minRefreshAhead)) {
		t.Fatal("reissue failed to restore registration")
	}
	if restarted.PrepareMessage(completedMessage("first")) != nil {
		t.Fatal("a repaired device must not replay a delivered turn")
	}
	history := completedMessage("in-gap")
	history.CompletedAt = during
	restarted.PrepareMessage(history)(t.Context())
	if got := p2.events(EventTurnCompleted); len(got) != 1 || got[0].DeviceID != "tablet" {
		t.Fatal("replayed an event from the paused window")
	}
	restarted.PrepareMessage(completedMessage("after"))(t.Context())
	if len(p2.events(EventTurnCompleted)) != 3 {
		t.Fatal("new turns should go to both devices")
	}
}

func TestV2StaleRejectionsCannotRetireReplacement(t *testing.T) {
	for _, tc := range []struct {
		name string
		err  error
	}{
		{"paused", ErrInvalidTicket}, {"gone", ErrDeviceUnregistered}, {"revoked", errTicketRevoked},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, _ := newTestManager(t, true)
			first := registerTerminal(t, m, "candidate", "initial", Device{})
			started, finish := make(chan struct{}), make(chan struct{})
			m.notifyer = func(_ context.Context, _ Notification) error {
				close(started)
				<-finish
				return tc.err
			}
			delivery := m.PrepareMessage(completedMessage("busy"))
			done := make(chan struct{})
			go func() { defer close(done); delivery(t.Context()) }()
			<-started
			current := registerTerminal(t, m, first.Ticket, "capabilities", first)
			close(finish)
			<-done
			if d, ok := m.Devices().Get("phone"); !ok || d.Paused || d.Version != current.Version || m.DeliveryStats()["stale_rejection"] != 1 {
				t.Fatal("late receipt changed the current registration")
			}
		})
	}
}

func TestV2ConcurrentCASAllowsSingleUpdate(t *testing.T) {
	m, _ := newTestManager(t, true)
	d := registerTerminal(t, m, "candidate", "initial", Device{})
	results := make(chan error, 2)
	for _, op := range []string{"one", "two"} {
		go func() {
			_, err := m.RegisterV2(d, RegistrationChange{Proof: d.Ticket, OperationID: op, Version: d.Version})
			results <- err
		}()
	}
	first, second := <-results, <-results
	if first != nil {
		first, second = second, first
	}
	if first != nil || !errors.Is(second, ErrRegistrationConflict) {
		t.Fatal("concurrent registrations both committed")
	}
}

func TestV2RetirementPersistsAndRejectsReplay(t *testing.T) {
	dir := t.TempDir()
	m, p := newTestManagerInDir(t, dir, true)
	original := registerTerminal(t, m, "private-first", "initial", Device{})
	m.PrepareMessage(completedMessage("first"))(t.Context())
	sent := p.events(EventTurnCompleted)[0]
	refreshed := registerTerminal(t, m, "private-second", "renew", original)
	restarted, p2 := newTestManagerInDir(t, dir, true)
	if record, outcome := restarted.LocateRouteForTicket(sent.ActionID, original.ID, refreshed.Ticket); outcome != OutcomeProceed || !record.Protected {
		t.Fatal("renewal broke existing route")
	}
	prepared := restarted.PrepareMessage(completedMessage("prepared"))
	restarted.recordDelivery(refreshed, ErrDeviceUnregistered)
	if _, ok := restarted.Devices().Get(original.ID); ok {
		t.Fatal("gone registration not retired")
	}
	raw, err := os.ReadFile(filepath.Join(dir, "push-devices.json"))
	if err != nil || bytes.Contains(raw, []byte("private-")) || bytes.Contains(raw, []byte("\"ticket\"")) {
		t.Fatal("retired slot should only contain a bounded marker")
	}
	again, _ := newTestManagerInDir(t, dir, true)
	if _, err := again.RegisterV2(original, RegistrationChange{OperationID: "initial"}); !errors.Is(err, ErrRegistrationConflict) {
		t.Fatal("retired creation replayed after restart")
	}
	if _, err := again.RegisterDevice(original); !errors.Is(err, ErrRegistrationConflict) {
		t.Fatal("older client overwrote retired registration")
	}
	replacement := registerTerminal(t, restarted, "private-third", "re-enable", Device{})
	if replacement.SubscriptionID == original.SubscriptionID || replacement.Version <= refreshed.Version {
		t.Fatal("new generation should not inherit snapshot identity")
	}
	prepared(t.Context())
	if len(p2.events(EventTurnCompleted)) > 0 {
		t.Fatal("newly registered recipient received a stale result")
	}
	if _, outcome := restarted.LocateRouteForTicket(sent.ActionID, replacement.ID, replacement.Ticket); outcome != OutcomeForbidden {
		t.Fatal("new registration read a stale notification")
	}
}

func TestV2RetirementBoundAndFailedPersistence(t *testing.T) {
	dir := t.TempDir()
	m, _ := newTestManagerInDir(t, dir, true)
	for i := range maxRetired + 1 {
		d := registerTerminal(t, m, "candidate", fmt.Sprintf("register-%d", i), Device{})
		m.recordDelivery(d, errTicketRevoked)
	}
	if len(m.devices.retired) != maxRetired || len(m.devices.Active()) != 0 {
		t.Fatal("retired records should be bounded and release capacity")
	}
	current := registerTerminal(t, m, "candidate", "current", Device{})
	m.devices.path = filepath.Join(m.devices.path, "not-a-directory")
	if err := m.UnregisterV2(current.ID, RegistrationChange{OperationID: "remove", Proof: current.Ticket, Version: current.Version}); err == nil {
		t.Fatal("removal should have failed")
	}
	m.recordDelivery(current, ErrInvalidTicket)
	if d, ok := m.devices.Get(current.ID); !ok || d.Paused || len(m.devices.retired) != maxRetired || m.DeliveryStats()["registration_write_failed"] != 1 {
		t.Fatal("failed transaction changed the in-memory registry")
	}
}

func TestNotificationDeliveryStatsAreBoundedAndIndependent(t *testing.T) {
	for _, tc := range []struct {
		category string
		status   int
		body     string
	}{
		{"accepted", 200, `{"delivered":true}`},
		{"rate_limited", 429, `{"error":"rate_limited"}`},
		{"apns_transient", 200, `{"delivered":false,"apns_status":503}`},
		{"apns_rejected", 200, `{"delivered":false,"apns_status":400}`},
		{"provider_rejected", 401, `{"error":"not_authorized"}`},
		{"provider_rejected", 403, `{"error":"not_an_invalid_ticket"}`},
		{"unknown", 502, `{"error":"invalid_ticket"}`},
		{"unknown", 200, `{"reason":"ignored"}`},
		{"unknown", 200, `not json`},
	} {
		t.Run(tc.category, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(tc.status)
				fmt.Fprint(w, tc.body)
			}))
			defer server.Close()
			m, _ := newTestManager(t, true, "phone")
			m.notifyer = NewClient(server.URL).Notify
			m.PrepareMessage(completedMessage("one"))(t.Context())
			stats := m.DeliveryStats()
			if stats["requested"] != 1 || stats[tc.category] != 1 || len(stats) != 2 || len(m.Devices().Active()) != 1 {
				t.Fatal("unexpected stats or automatic retry")
			}
		})
	}
}
