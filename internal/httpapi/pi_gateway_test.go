package httpapi

import (
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func TestPiListChangeOnlyInvalidatesAuthorizedDirectory(t *testing.T) {
	policy, project := newInboundPolicyForTest(t, "pi")
	cwd, err := filepath.EvalSymlinks(project)
	if err != nil {
		t.Fatal(err)
	}
	valid := `{"cwd":` + quoteJSON(cwd) + `}`
	for _, tc := range []struct {
		params  string
		forward bool
	}{
		{valid, true},
		{`{"cwd":"."}`, false},
		{`{"cwd":` + quoteJSON(cwd+"/.") + `}`, false},
		{`{"cwd":` + quoteJSON(filepath.Dir(cwd)) + `}`, false},
		{`{"cwd":` + quoteJSON(cwd) + `,"threadId":"allowed"}`, false},
	} {
		frame := []byte(`{"method":"_mimi/pi/threadListChanged","params":` + tc.params + `}`)
		_, forward, policyErr := policy.observeUpstreamFrame(websocket.TextMessage, frame)
		if policyErr != nil || forward != tc.forward {
			t.Errorf("%s: forward=%v, err=%v", tc.params, forward, policyErr)
		}
	}
	started := []byte(`{"method":"thread/started","params":{"thread":{"id":"desktop","cwd":` + quoteJSON(cwd) + `}}}`)
	if _, forward, _ := policy.observeUpstreamFrame(websocket.TextMessage, started); forward {
		t.Fatal("invalidation must not authorize a new thread")
	}
	policy.runtimeID = "codex"
	if _, forward, _ := policy.observeUpstreamFrame(websocket.TextMessage, []byte(`{"method":"_mimi/pi/threadListChanged","params":`+valid+`}`)); forward {
		t.Fatal("other runtimes cannot invalidate the Pi list")
	}
}

func TestPiChannelIsOptInAndNeverFallsBackToCodex(t *testing.T) {
	cfg, projects, _, _ := appServerGatewayBaseFixture(t)
	router := &Router{cfg: cfg, projects: projects}
	req := httptest.NewRequest("GET", "/api/app-server/config", nil)
	for _, channel := range router.appServerChannels(req) {
		if channel.ID == "pi" {
			t.Fatal("Pi should be opt-in")
		}
	}
	router.cfg.Pi.Enabled = true
	router.cfg.Pi.AdapterBin = filepath.Join(t.TempDir(), "missing")
	for _, ch := range router.appServerChannels(req) {
		if ch.ID != "pi" {
			continue
		}
		if ch.GatewayAvailable || !ch.Capabilities.History || !ch.Capabilities.Streaming ||
			!slices.Contains(ch.Methods, "thread/resume") || slices.Contains(ch.Methods, "thread/fork") ||
			appServerServerRequestAllowed("pi", "item/commandExecution/requestApproval") {
			t.Fatalf("unexpected Pi channel: %+v", ch)
		}
		return
	}
	t.Fatal("enabled Pi should report its unavailable adapter")
}

func TestPiChannelReportsSocketPathLimit(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Pi requires Unix sockets")
	}
	cfg, projects, _, _ := appServerGatewayBaseFixture(t)
	adapter := filepath.Join(t.TempDir(), "adapter")
	if err := os.WriteFile(adapter, []byte("#!/bin/sh\necho socket_path_too_long\nexit 1\n"), 0700); err != nil {
		t.Fatal(err)
	}
	cfg.Pi.Enabled = true
	cfg.Pi.Bin, cfg.Pi.AdapterBin = adapter, adapter
	router := &Router{cfg: cfg, projects: projects}
	ch := router.piChannelConfig(httptest.NewRequest("GET", "/api/app-server/config", nil))
	if ch.GatewayAvailable || ch.Bridge.Healthy || ch.Bridge.Status != "socket_path_too_long" ||
		!strings.Contains(ch.Bridge.Fix, "主目录") {
		t.Fatalf("unexpected Pi path diagnostic: %+v", ch.Bridge)
	}
}

func TestPiRequiresExplicitFullAccessForWritesOnly(t *testing.T) {
	cfg, projects, _, cwd := appServerGatewayBaseFixture(t)
	router := &Router{cfg: cfg, projects: projects}
	if _, err := router.validateGatewayPolicyParams("pi", "thread/resume", map[string]any{"cwd": cwd, "threadId": "one"}); err != nil {
		t.Fatal(err)
	}
	for _, method := range []string{"thread/start", "turn/start", "turn/steer"} {
		for _, tc := range []struct {
			mode, approval string
			allowed        bool
		}{
			{"", "", false}, {"read-only", "on-request", false}, {"workspace-write", "never", false},
			{"danger-full-access", "on-request", false}, {"danger-full-access", "never", true},
		} {
			params := map[string]any{"cwd": cwd}
			if method == "turn/steer" {
				delete(params, "cwd")
			}
			if tc.mode != "" {
				params["approvalPolicy"] = tc.approval
				if method == "thread/start" {
					params["sandbox"] = tc.mode
				} else {
					params["sandboxPolicy"] = map[string]any{"type": tc.mode}
				}
			}
			if _, err := router.validateGatewayPolicyParams("pi", method, params); (err == nil) != tc.allowed {
				t.Errorf("%s with %+v: %v", method, tc, err)
			}
		}
	}
}
