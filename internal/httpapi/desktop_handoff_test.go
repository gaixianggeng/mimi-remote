package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gorilla/websocket"
)

func TestDesktopPreviewUsesOnlyAppServerAndPreservesScopeChecks(t *testing.T) {
	_, r, cwd := buildAppServerGatewayFixture(t, "", nil)
	locks := &stubGatewayWriterLocks{known: true}
	r.codexWriterLocks = locks
	p := newAppServerGatewayPolicy(r, "codex")
	defer p.close()
	if !r.codexAppServerChannel(httptest.NewRequest(http.MethodGet, "/", nil), true).Capabilities.AppServerOnlyReads {
		t.Fatal("missing capability")
	}
	request := func(id int, method string, params map[string]any) {
		t.Helper()
		params["mimiAppServerOnly"] = true
		raw, err := json.Marshal(map[string]any{"id": id, "method": method, "params": params})
		if err != nil {
			t.Fatal(err)
		}
		frame, denied := p.validateClientFrame(websocket.TextMessage, raw)
		if denied != nil || bytes.Contains(frame, []byte("mimiAppServerOnly")) {
			t.Fatal("authorized request was rejected or leaked its gateway flag", denied)
		}
	}
	reply := func(id int, result map[string]any, allowed bool) {
		t.Helper()
		raw, err := json.Marshal(map[string]any{"id": id, "result": result})
		if err != nil {
			t.Fatal(err)
		}
		frame, ok, denied := p.observeUpstreamFrame(websocket.TextMessage, raw)
		if allowed != ok || (denied != nil) == allowed {
			t.Fatalf("unexpected policy result: allowed=%v forwarded=%v error=%v", allowed, ok, denied)
		}
		if len(locks.requested) != 0 {
			t.Fatal("preview invoked desktop inspection")
		}
		if allowed && (!bytes.Contains(frame, []byte("preview-only")) ||
			bytes.Contains(frame, []byte("externalActivity")) || bytes.Contains(frame, []byte("writerHeldElsewhere"))) {
			t.Fatal("preview returned stale annotations or lost the authorized thread")
		}
	}
	row := map[string]any{"id": "preview-only", "cwd": cwd, "status": map[string]any{"type": "notLoaded"},
		"externalActivity": "untrusted", "writerHeldElsewhere": true}
	request(1, "thread/list", map[string]any{"limit": 40})
	reply(1, map[string]any{"data": []any{row}, "nextCursor": nil}, true)
	request(2, "thread/list", map[string]any{"limit": 40, "cwd": cwd})
	reply(2, map[string]any{"data": []any{row}, "nextCursor": nil}, true)
	request(3, "thread/read", map[string]any{"threadId": "preview-only"})
	reply(3, map[string]any{"thread": row}, true)
	request(4, "thread/read", map[string]any{"threadId": "preview-only"})
	reply(4, map[string]any{"thread": map[string]any{"id": "preview-only", "cwd": t.TempDir()}}, false)
	// Normal foreground reads on this same connection still use their own policy.
	if _, denied := p.validateClientFrame(websocket.TextMessage, []byte(`{"id":5,"method":"thread/read","params":{"threadId":"preview-only"}}`)); denied != nil {
		t.Fatal(denied)
	}
	raw, _ := json.Marshal(map[string]any{"id": 5, "result": map[string]any{"thread": row}})
	if _, ok, denied := p.observeUpstreamFrame(websocket.TextMessage, raw); !ok || denied != nil || len(locks.requested) != 1 {
		t.Fatal("normal read did not keep its own observation policy")
	}
	for _, msg := range []string{
		`{"id":6,"method":"thread/read","params":{"threadId":"preview-only","mimiAppServerOnly":"true"}}`,
		`{"id":7,"method":"thread/read","params":{"threadId":"unauthorized","mimiAppServerOnly":true}}`,
		`{"id":8,"method":"thread/queue/start","params":{"threadId":"preview-only","queuedSubmissionId":"q","mimiAppServerOnly":true}}`,
	} {
		if _, denied := p.validateClientFrame(websocket.TextMessage, []byte(msg)); denied == nil {
			t.Fatal("invalid use of preview mode accepted")
		}
	}
}

type desktopFixture struct {
	handler http.Handler
	r       *Router
	calls   []string
	state   string
}

func newDesktopFixture(t *testing.T) *desktopFixture {
	t.Helper()
	h, r, cwd := buildAppServerGatewayFixture(t, "", func(c *config.Config) {
		c.AppServer.Transport = "local"
		c.Auth.AllowQueryToken = true
	})
	r.installationID = "test-installation"
	f := &desktopFixture{handler: h, r: r, state: "ready"}
	r.desktopHandoff.run = func(_ context.Context, expected string) (string, string) {
		f.calls = append(f.calls, expected)
		return f.state, "private-instance"
	}
	scope, ok := r.gatewayScopeForPath(cwd)
	if !ok {
		t.Fatal("test scope")
	}
	policy := newAppServerGatewayPolicy(r, "codex")
	t.Cleanup(policy.close)
	for _, id := range []string{"one", "two", "push", "readonly", "blocked"} {
		policy.allowThread(appServerGatewayAllowedThread{id: id, runtimeID: "codex", cwd: cwd, scopeID: scope.id,
			pushSeededOnly: id == "push", readOnly: id == "readonly", directInputKnown: id == "blocked"})
	}
	return f
}

func (f *desktopFixture) post(t *testing.T, body any, code int) desktopHandoffResponse {
	t.Helper()
	data, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodPost, desktopHandoffPath, bytes.NewReader(data))
	req.Header.Set("Authorization", "Bearer "+testToken)
	w := httptest.NewRecorder()
	f.handler.ServeHTTP(w, req)
	if w.Code != code {
		t.Fatalf("status=%d expected=%d", w.Code, code)
	}
	if strings.Contains(w.Body.String(), "private-instance") {
		t.Fatal("leaked process metadata")
	}
	var result desktopHandoffResponse
	if code == 200 {
		if w.Header().Get("Cache-Control") != "no-store" || json.Unmarshal(w.Body.Bytes(), &result) != nil {
			t.Fatal("unexpected response")
		}
	}
	return result
}

func TestDesktopControlRequiresCoreAuthAndWritableLocalScope(t *testing.T) {
	f := newDesktopFixture(t)
	for _, path := range []string{desktopHandoffPath, desktopHandoffPath + "?token=" + testToken} {
		req := httptest.NewRequest("POST", path, strings.NewReader(`{"thread_id":"one","action":"prepare"}`))
		w := httptest.NewRecorder()
		f.handler.ServeHTTP(w, req)
		if w.Code != 401 {
			t.Fatal("expected bearer authentication")
		}
	}
	for _, id := range []string{"other", "push", "readonly", "blocked"} {
		f.post(t, desktopHandoffRequest{ThreadID: id, Action: "prepare"}, 403)
	}
	f.post(t, map[string]any{"thread_id": "one", "action": "prepare", "target": "anything"}, 400)
	f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "quit"}, 400)
	f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "prepare", Confirmed: true}, 400)
	f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "quit", ConfirmationID: "no-confirm"}, 400)
	for _, mutate := range []func(*Router){
		func(r *Router) { r.cfg.AppServer.Transport = "ssh" },
		func(r *Router) { r.cfg.AppServer.SharedCodexHome = "other" },
		func(r *Router) { r.cfg.DevInsecure = true },
		func(r *Router) { r.installationID = "" },
		func(r *Router) { r.desktopHandoff.run = nil },
	} {
		test := newDesktopFixture(t)
		mutate(test.r)
		if test.r.codexAppServerChannel(httptest.NewRequest("GET", "/", nil), true).Capabilities.DesktopHandoff {
			t.Fatal("advertised unsupported capability")
		}
		test.post(t, desktopHandoffRequest{ThreadID: "one", Action: "prepare"}, 403)
		if len(test.calls) != 0 {
			t.Fatal("helper should not run")
		}
	}
	if len(f.calls) != 0 {
		t.Fatal("unauthorized helper invocation")
	}
}

func TestDesktopControlOneUseAndFreshConfirmation(t *testing.T) {
	for _, state := range []string{"exited", "unknown", "refused", "waiting", "disabled", "not_running", "changed"} {
		t.Run(state, func(t *testing.T) {
			f := newDesktopFixture(t)
			if !f.r.codexAppServerChannel(httptest.NewRequest("GET", "/", nil), true).Capabilities.DesktopHandoff {
				t.Fatal("missing capability")
			}
			req := desktopHandoffRequest{ThreadID: "one", Action: "prepare"}
			prepared := f.post(t, req, 200)
			if prepared.State != "ready" || prepared.ConfirmationID == "" || len(f.calls) != 1 || f.calls[0] != "" {
				t.Fatal("missing confirmation")
			}
			f.post(t, req, 429)
			req = desktopHandoffRequest{ThreadID: "two", Action: "quit", ConfirmationID: prepared.ConfirmationID, Confirmed: true}
			if f.post(t, req, 200).State != "expired" {
				t.Fatal("confirmation applied to another thread")
			}
			req.ThreadID = "one"
			f.state = state
			if f.post(t, req, 200).State != state || f.post(t, req, 200).State != "expired" {
				t.Fatal("unexpected response or replay")
			}
			if len(f.calls) != 2 || f.calls[1] != "private-instance" {
				t.Fatal("expected one instance-bound quit")
			}
		})
	}
}

func TestDesktopControlPreviewExpiresAndCannotBeReused(t *testing.T) {
	for _, change := range []func(*Router){
		func(r *Router) { r.desktopHandoff.pending.expires = time.Now().Add(-time.Second) },
		func(r *Router) { r.installationID = "changed" },
		func(r *Router) { r.desktopHandoff.pending.scopeID = "other" },
		func(r *Router) { r.desktopHandoff.pending.cwd = "other" },
	} {
		f := newDesktopFixture(t)
		prepared := f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "prepare"}, 200)
		change(f.r)
		got := f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "quit", Confirmed: true, ConfirmationID: prepared.ConfirmationID}, 200)
		if got.State != "expired" || len(f.calls) != 1 {
			t.Fatal("stale confirmation launched helper")
		}
	}
	f := newDesktopFixture(t)
	f.state = "disabled"
	prepared := f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "prepare"}, 200)
	if prepared.State != "disabled" || prepared.ConfirmationID != "" {
		t.Fatal("disabled Mac issued confirmation")
	}
}

func TestDesktopQuitStatusIsReadOnlyAndPreservesAnotherPreview(t *testing.T) {
	f := newDesktopFixture(t)
	prepare := desktopHandoffRequest{ThreadID: "one", Action: "prepare"}
	id := f.post(t, prepare, 200).ConfirmationID
	status := desktopHandoffRequest{ThreadID: "one", Action: "status", ConfirmationID: id}
	if f.post(t, status, 200).State != "expired" {
		t.Fatal("unconsumed preview used for status")
	}
	f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "status"}, 400)
	status.Confirmed = true
	f.post(t, status, 400)
	status.Confirmed = false
	f.state = "unknown"
	quit := desktopHandoffRequest{ThreadID: "one", Action: "quit", ConfirmationID: id, Confirmed: true}
	if f.post(t, quit, 200).State != "unknown" {
		t.Fatal("missing ambiguous receipt")
	}
	status.ThreadID = "two"
	if f.post(t, status, 200).State != "expired" || len(f.calls) != 2 {
		t.Fatal("status escaped its thread")
	}
	status.ThreadID = "one"
	f.state = "ready"
	f.r.desktopHandoff.nextProbe = time.Time{}
	other := f.post(t, desktopHandoffRequest{ThreadID: "two", Action: "prepare"}, 200)
	if got := f.post(t, status, 200); got.State != "waiting" || got.ConfirmationID != "" {
		t.Fatal("same app must stay pending without granting another quit")
	}
	f.post(t, status, 429)
	f.r.desktopHandoff.nextCheck = time.Time{}
	f.state = "not_running"
	if f.post(t, status, 200).State != "not_running" || f.post(t, quit, 200).State != "expired" {
		t.Fatal("late exit or single-use confirmation lost")
	}
	if len(f.calls) != 5 || f.calls[3] != "" || f.calls[4] != "" {
		t.Fatal("status must only inspect, never request quit")
	}
	quit.ThreadID, quit.ConfirmationID = "two", other.ConfirmationID
	if f.post(t, quit, 200).State != "not_running" {
		t.Fatal("status invalidated another device's preview")
	}
}

func TestDesktopQuitStatusDetectsRelaunchAndExpiry(t *testing.T) {
	for _, expire := range []bool{false, true} {
		f := newDesktopFixture(t)
		id := f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "prepare"}, 200).ConfirmationID
		f.state = "waiting"
		f.post(t, desktopHandoffRequest{ThreadID: "one", Action: "quit", ConfirmationID: id, Confirmed: true}, 200)
		status := desktopHandoffRequest{ThreadID: "one", Action: "status", ConfirmationID: id}
		f.r.desktopHandoff.run = func(_ context.Context, expected string) (string, string) {
			if expected != "" || expire {
				t.Fatal("unexpected helper invocation")
			}
			return "ready", "replacement"
		}
		if expire {
			f.r.desktopHandoff.lastQuit.expires = time.Now().Add(-time.Second)
		} else if f.post(t, status, 200).State != "changed" {
			t.Fatal("restart not detected")
		}
		if f.post(t, status, 200).State != "expired" {
			t.Fatal("stale quit still available")
		}
	}
}

func TestDesktopControlSerializesConfirmationsAndRejectsUnexpectedStates(t *testing.T) {
	f := newDesktopFixture(t)
	prepare := desktopHandoffRequest{ThreadID: "one", Action: "prepare"}
	proposal := f.post(t, prepare, http.StatusOK)
	quit := desktopHandoffRequest{
		ThreadID: "one", Action: "quit", Confirmed: true, ConfirmationID: proposal.ConfirmationID,
	}
	// Simulate a second paired client submitting while the Mac displays a save dialog.
	f.r.desktopHandoff.run = func(_ context.Context, instance string) (string, string) {
		if instance != "private-instance" {
			t.Fatal("unexpected instance")
		}
		f.post(t, prepare, http.StatusConflict)
		f.post(t, quit, http.StatusConflict)
		return "ready", "replacement"
	}
	if result := f.post(t, quit, http.StatusOK); result.State != "unavailable" || result.ConfirmationID != "" {
		t.Fatal("a quit response cannot grant another confirmation")
	}
	if result := f.post(t, quit, http.StatusOK); result.State != "expired" {
		t.Fatal("indeterminate completion must consume the confirmation")
	}
}
