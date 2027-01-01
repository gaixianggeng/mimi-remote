package httpapi

import (
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

func TestAgyTurnAfterForkPreservesSessionEffort(t *testing.T) {
	for _, params := range []map[string]any{
		{"threadId": "copy"},
		{"threadId": "copy", "effort": nil},
		{"threadId": "copy", "effort": "  ", gatewayPreserveThreadPermissionsParam: true},
	} {
		got := sanitizedGatewayTurnParams(appServerRuntimeAgyID, params, "/workspace")
		if _, set := got["effort"]; set {
			t.Errorf("an unspecified effort must keep the current agy session setting, got %v", got["effort"])
		}
	}
	for _, effort := range []string{"none", "low", "medium", "high", "xhigh", "max"} {
		got := sanitizedGatewayTurnParams(appServerRuntimeAgyID, map[string]any{"effort": effort}, "/workspace")
		if got["effort"] != effort {
			t.Errorf("expected explicit agy effort %s, got %v", effort, got["effort"])
		}
	}
	codex := sanitizedGatewayTurnParams(appServerRuntimeCodexID, map[string]any{}, "/workspace")
	if codex["effort"] != defaultCodexReasoningEffort {
		t.Fatal("missing Codex default effort")
	}
}

func TestAgyForkGatedByChannelAndWorkspace(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cwd, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	another := t.TempDir()
	dirs := []config.ProjectConfig{
		{ID: "primary", Name: "Primary", Path: cwd},
		{ID: "other", Name: "Other", Path: another},
	}
	registry, err := projects.NewRegistry(dirs)
	if err != nil {
		t.Fatal(err)
	}
	r := &Router{
		cfg: config.Config{
			Projects: dirs,
			Agy:      config.AgyConfig{Enabled: true, AdapterBin: "mimi-agy-adapter", Env: map[string]string{agybridge.AgyBinaryEnvKey: exe}},
		},
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
		agyAdapter:     newAgyAdapterSupervisor(),
	}
	caps := &agybridge.AdapterCapabilities{Methods: []string{"thread/fork", "thread/start", "thread/read"}}
	probe := agyAdapterProbe{Status: "ready", Healthy: true, CheckedAt: time.Now(), CLIVersion: "1.5.0", Capabilities: caps}
	policy := newAppServerGatewayPolicy(r, appServerRuntimeAgyID)
	ch := func() bool {
		result := r.agyChannelConfig(httptest.NewRequest("GET", "/api/app-server/config", nil))
		return slices.Contains(result.Methods, "thread/fork")
	}
	requestID := 0
	allowed := func(params map[string]any) bool {
		requestID++
		raw, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": requestID, "method": "thread/fork", "params": params})
		if err != nil {
			t.Fatal(err)
		}
		_, rejection := policy.validateClientFrame(websocket.TextMessage, raw)
		return rejection == nil
	}
	valid := map[string]any{"threadId": "source", "cwd": cwd, "excludeTurns": true}
	r.setAgyAdapterProbe(probe)
	if ch() || allowed(valid) {
		t.Fatal("old CLI exposed fork")
	}
	probe.CLIVersion = "1.6.7"
	probe.Capabilities = &agybridge.AdapterCapabilities{Methods: []string{"thread/read"}}
	r.setAgyAdapterProbe(probe)
	if ch() {
		t.Fatal("legacy adapter exposed fork")
	}
	probe.Capabilities = caps
	r.setAgyAdapterProbe(probe)
	if !ch() || allowed(valid) {
		t.Fatal("expected channel support but not access before source authorization")
	}
	policy.allowThread(appServerGatewayAllowedThread{
		id: "source", runtimeID: appServerRuntimeAgyID, cwd: cwd, scopeID: "primary", canAcceptDirectInput: true, directInputKnown: true,
	})
	if !allowed(valid) {
		t.Fatal("expected same-workspace fork to be allowed")
	}
	for _, params := range []map[string]any{
		{"threadId": "source", "cwd": another},
		{"threadId": "source", "cwd": cwd, "lastTurnId": "prior"},
		{"threadId": "source", "cwd": cwd, "forkPoint": "prior"},
		{"threadId": "source", "cwd": cwd, "mimiPreserveThreadPermissions": true},
		{"threadId": "source", "cwd": cwd, "approvalPolicy": "never", "sandbox": "danger-full-access"},
	} {
		if allowed(params) {
			t.Fatal("unexpected fork outside supported scope")
		}
	}
	probe.CLIVersion = "1.5.0"
	r.setAgyAdapterProbe(probe)
	if allowed(valid) {
		t.Fatal("cached workspace authorization must not bypass version change")
	}
}
