package httpapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/config"
)

func TestDisabledCodexSkipsProbeGatewayAndQuotaButPreservesClaudeChannel(t *testing.T) {
	off := false
	r := &Router{cfg: config.Config{Codex: config.CodexConfig{Enabled: &off}, Claude: config.ClaudeConfig{Enabled: true}}}
	state := r.probeCodexRuntime(context.Background())
	if state.Enabled || state.State != runtimeStateDisabled || state.RateLimits != nil {
		t.Fatalf("bad disabled state: %+v", state)
	}
	if check := r.appServerUpstreamReadinessCheck(context.Background()); !check.OK {
		t.Fatal("disabled Codex made host unready")
	}
	req := httptest.NewRequest(http.MethodGet, "/api/app-server/ws", nil)
	rec := httptest.NewRecorder()
	r.appServerCodexGatewayWS(rec, req)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("disabled gateway = %d", rec.Code)
	}
	channels := r.appServerChannels(req)
	if len(channels) != 1 || channels[0].RuntimeID != "claude" {
		t.Fatalf("wrong channels: %+v", channels)
	}
	rec = httptest.NewRecorder()
	r.voiceTranscribeHandler(rec, httptest.NewRequest(http.MethodPost, "/api/voice/transcribe", strings.NewReader("{}")))
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatal("disabled Codex still allowed transcription")
	}
}

func TestAppServerConfigPrefersCodexWithoutRefreshingOtherRuntimes(t *testing.T) {
	upstream, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstream, nil)
	router.cfg.Claude.Enabled = true
	router.cfg.Claude.BridgeBin = filepath.Join(t.TempDir(), "missing-claude-bridge")
	router.cfg.Agy.Enabled = true

	const path = "/api/app-server/config"
	unauthorized := httptest.NewRecorder()
	handler.ServeHTTP(unauthorized, httptest.NewRequest(http.MethodGet, path+"?runtime=codex", nil))
	if unauthorized.Code != http.StatusUnauthorized {
		t.Fatalf("scoped config status = %d, want %d", unauthorized.Code, http.StatusUnauthorized)
	}

	readConfig := func(path string) appServerConfigResponse {
		t.Helper()
		recorder := httptest.NewRecorder()
		handler.ServeHTTP(recorder, authedRequest(t, http.MethodGet, path, nil))
		if recorder.Code != http.StatusOK {
			t.Fatalf("config status = %d, body: %s", recorder.Code, recorder.Body)
		}
		var response appServerConfigResponse
		if err := json.NewDecoder(recorder.Body).Decode(&response); err != nil {
			t.Fatal(err)
		}
		return response
	}

	preferred := readConfig(path + "?runtime=codex")
	if preferred.ConfigScope != "codex" || !preferred.Runtime.GatewayAvailable ||
		len(preferred.Channels) != 1 || preferred.Channels[0].RuntimeID != "codex" ||
		!preferred.Channels[0].GatewayAvailable || len(preferred.Projects) != 1 {
		t.Fatalf("invalid Codex scope: %+v", preferred)
	}
	if !router.claudeBridgeProbe().CheckedAt.IsZero() || !router.agyAdapterProbeSnapshot().CheckedAt.IsZero() {
		t.Fatal("Codex scope refreshed another runtime")
	}

	// Exercise Claude's full discovery without probing an AGY installation on the test host.
	router.cfg.Agy.Enabled = false
	full := readConfig(path)
	if full.ConfigScope != "" || len(full.Channels) != 2 || full.Channels[1].RuntimeID != "claude" ||
		router.claudeBridgeProbe().CheckedAt.IsZero() {
		t.Fatalf("invalid full config: %+v", full)
	}

	disabled := false
	router.cfg.Codex.Enabled = &disabled
	fallback := readConfig(path + "?runtime=codex")
	if fallback.ConfigScope != "" || fallback.Runtime.GatewayAvailable ||
		len(fallback.Channels) != 1 || fallback.Channels[0].RuntimeID != "claude" {
		t.Fatalf("preferred query did not fall back to full config: %+v", fallback)
	}
}

func TestModuleStatusIsResidentStateAndRequiresLoopbackAndAuthentication(t *testing.T) {
	upstream, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, r := appServerGatewayRouterFixtureWithRouter(t, upstream, nil)
	calls := 0
	r.networkAvailability = func(context.Context) (bool, bool) {
		calls++
		return true, false
	}
	off := false
	r.cfg.Codex.Enabled = &off
	r.cfg.Claude.Enabled = true
	r.cfg.Network.AllowTailscale = &off
	r.cfg.Network.AllowLAN = true
	unauth := httptest.NewRecorder()
	handler.ServeHTTP(unauth, httptest.NewRequest(http.MethodGet, "/api/host/modules", nil))
	if unauth.Code != http.StatusUnauthorized {
		t.Fatalf("auth not required: %d", unauth.Code)
	}
	remote := httptest.NewRequest(http.MethodGet, "/api/host/modules", nil)
	remote.RemoteAddr = "192.168.50.3:9000"
	rec := httptest.NewRecorder()
	r.moduleStatusHandler(rec, remote)
	if rec.Code != http.StatusForbidden {
		t.Fatal("module status exposed remotely")
	}
	local := httptest.NewRequest(http.MethodGet, "http://127.0.0.1/api/host/modules", nil)
	local.RemoteAddr = "127.0.0.1:9000"
	rec = httptest.NewRecorder()
	r.moduleStatusHandler(rec, local)
	var status config.ModuleStatus
	if err := json.Unmarshal(rec.Body.Bytes(), &status); err != nil {
		t.Fatal(err)
	}
	if calls != 1 || !status.TailscaleAvailable || status.LANAvailable {
		t.Fatalf("unexpected availability: calls=%d status=%+v", calls, status)
	}
	if status.CodexEnabled || !status.ClaudeEnabled || status.TailscaleEnabled || !status.LANEnabled {
		t.Fatalf("wrong resident flags: %+v", status)
	}
}

func TestAllAgentsOffCannotIssueLocalOrTailcatPairing(t *testing.T) {
	off := false
	r := &Router{cfg: config.Config{Codex: config.CodexConfig{Enabled: &off}, Auth: config.AuthConfig{Token: "module-test-only"}}}
	req := httptest.NewRequest(http.MethodPost, "http://127.0.0.1/api/pair/local", nil)
	req.RemoteAddr = "127.0.0.1:1000"
	req.Header.Set(localPairingHeader, "1")
	rec := httptest.NewRecorder()
	r.localPairingClaimHandler(rec, req)
	if rec.Code != http.StatusServiceUnavailable || strings.Contains(rec.Body.String(), "module-test-only") {
		t.Fatal("local pairing returned credentials")
	}
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "/api/tailcat/local", strings.NewReader(`{"action":"pair"}`))
	req.Header.Set("Authorization", "Bearer module-test-only")
	r.tailcatLocalAction(rec, req)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatal("Tailcat pairing should fail before invoking sidecar")
	}
}
