package httpapi

import (
	"encoding/json"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gorilla/websocket"
)

func TestGatewayIdleWriterPerLoadOptIn(t *testing.T) {
	_, r, cwd := buildAppServerGatewayFixture(t, "", func(c *config.Config) {
		c.AppServer.Transport = "local"
	})
	req := httptest.NewRequest("GET", "/", nil)
	if !r.codexAppServerChannel(req, true).Capabilities.ReleaseWriterWhenIdle {
		t.Fatal("local Codex should advertise idle release")
	}
	scope, ok := r.gatewayScopeForPath(cwd)
	if !ok {
		t.Fatal("missing project scope")
	}
	for _, method := range []string{"thread/start", "thread/resume"} {
		for _, enabled := range []bool{false, true} {
			p := newAppServerGatewayPolicy(r, "codex")
			params := map[string]any{"cwd": cwd, "config": map[string]any{"thread_unload_delay_secs": 123, "extra": true}}
			if method == "thread/resume" {
				p.allowThread(appServerGatewayAllowedThread{id: "one", runtimeID: "codex", cwd: cwd, scopeID: scope.id})
				params["threadId"] = "one"
				params[gatewayPreserveThreadPermissionsParam] = true
			}
			if enabled {
				params[gatewayReleaseWriterWhenIdleParam] = true
			}
			frame, err := json.Marshal(map[string]any{"id": 1, "method": method, "params": params})
			if err != nil {
				t.Fatal(err)
			}
			payload, rejection := p.validateClientFrame(websocket.TextMessage, frame)
			if rejection != nil {
				t.Fatal(rejection.message)
			}
			p.close()
			out := decodeGatewayParamsForTest(t, payload)
			if _, ok := out[gatewayReleaseWriterWhenIdleParam]; ok {
				t.Fatal("gateway opt-in leaked upstream")
			}
			cfg, _ := out["config"].(map[string]any)
			if enabled && (len(cfg) != 1 || cfg["thread_unload_delay_secs"] != float64(0)) || !enabled && out["config"] != nil {
				t.Fatalf("unexpected %s config for opt-in=%t: %v", method, enabled, cfg)
			}
			if method == "thread/resume" && (out["approvalPolicy"] != nil || out["sandbox"] != nil) {
				t.Fatal("resume changed permissions")
			}
		}
	}
	p := newAppServerGatewayPolicy(r, "codex")
	p.allowThread(appServerGatewayAllowedThread{id: "child", runtimeID: "codex", cwd: cwd, scopeID: scope.id, readOnly: true})
	frame, _ := json.Marshal(map[string]any{"id": 1, "method": "thread/resume", "params": map[string]any{
		"cwd": cwd, "threadId": "child", gatewayReleaseWriterWhenIdleParam: true,
	}})
	if _, rejection := p.validateClientFrame(websocket.TextMessage, frame); rejection == nil {
		t.Fatal("read-only thread accepted")
	}
}

func TestGatewayIdleWriterRequiresLocalCodex(t *testing.T) {
	_, r, cwd := buildAppServerGatewayFixture(t, "", nil)
	if r.codexAppServerChannel(httptest.NewRequest("GET", "/", nil), true).Capabilities.ReleaseWriterWhenIdle {
		t.Fatal("unexpected SSH capability")
	}
	for _, tt := range []struct {
		transport, sharedHome, runtime, method string
		value                                  any
	}{
		{"ssh", "", "codex", "thread/resume", true},
		{"local", "/tmp/isolated-codex-home", "codex", "thread/start", true},
		{"local", "/tmp/isolated-codex-home", "codex", "thread/resume", true},
		{"local", "", "claude", "thread/start", true},
		{"local", "", "codex", "thread/fork", true},
		{"local", "", "codex", "turn/start", true},
		{"local", "", "codex", "thread/start", false},
		{"local", "", "codex", "thread/resume", "true"},
	} {
		r.cfg.AppServer.Transport = tt.transport
		r.cfg.AppServer.SharedCodexHome = tt.sharedHome
		if tt.sharedHome != "" && r.codexAppServerChannel(httptest.NewRequest("GET", "/", nil), true).Capabilities.ReleaseWriterWhenIdle {
			t.Fatalf("isolated shared_codex_home should not advertise idle release: %+v", tt)
		}
		if _, err := r.validateGatewayPolicyParams(tt.runtime, tt.method, map[string]any{
			"cwd": cwd, gatewayReleaseWriterWhenIdleParam: tt.value,
		}); err == nil || !strings.Contains(err.Error(), gatewayReleaseWriterWhenIdleParam) {
			t.Fatalf("unexpectedly allowed %+v", tt)
		}
	}
}
