package httpapi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/claudebridge"
	"github.com/google/uuid"
	"github.com/gorilla/websocket"
)

func claudeHandoffFixture(t *testing.T) (*appServerGatewayPolicy, appServerGatewayAllowedThread) {
	t.Helper()
	base, dir := newInboundPolicyForTest(t, appServerRuntimeClaudeID)
	r := base.router
	r.cfg.Claude.Enabled = true
	r.setClaudeBridgeProbe(appServerBridgeProbe{
		Healthy: true,
		Adapter: &claudebridge.AdapterCapabilities{Methods: []string{claudeHandoffPrepare, claudeHandoffFinish}},
	})
	p := newAppServerGatewayPolicy(r, appServerRuntimeClaudeID)
	return p, appServerGatewayAllowedThread{
		id: uuid.NewString(), runtimeID: appServerRuntimeClaudeID,
		cwd: canonicalPathBestEffort(dir), scopeID: "project",
		directInputKnown: true, canAcceptDirectInput: true, rawDirectInput: rawDirectInputAllow,
	}
}

func claudeHandoffRequest(t *testing.T, method string, params map[string]any) []byte {
	t.Helper()
	frame, err := json.Marshal(map[string]any{"method": method, "id": 1, "params": params})
	if err != nil {
		t.Fatal(err)
	}
	return frame
}

func TestClaudeHandoffRequiresBothDeclaredMethods(t *testing.T) {
	for _, tc := range []struct {
		name      string
		methods   []string
		unhealthy bool
		want      bool
	}{
		{name: "legacy"},
		{name: "older adapter", methods: []string{"thread/read", "turn/interrupt"}},
		{name: "prepare only", methods: []string{claudeHandoffPrepare}},
		{name: "finish only", methods: []string{claudeHandoffFinish}},
		{name: "unhealthy", methods: []string{claudeHandoffPrepare, claudeHandoffFinish}, unhealthy: true},
		{name: "both", methods: []string{claudeHandoffPrepare, claudeHandoffFinish}, want: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, _ := claudeHandoffFixture(t)
			probe := appServerBridgeProbe{Healthy: !tc.unhealthy, Version: "99.0.0"}
			if tc.methods != nil {
				probe.Adapter = &claudebridge.AdapterCapabilities{Methods: tc.methods}
			}
			p.router.setClaudeBridgeProbe(probe)
			channels := p.router.appServerChannels(httptest.NewRequest("GET", "/api/app-server/config", nil))
			idx := slices.IndexFunc(channels, func(c appServerChannel) bool { return c.ID == appServerRuntimeClaudeID })
			if idx < 0 || channels[idx].Capabilities.ClaudeHandoff != tc.want {
				t.Fatal("unexpected Claude handoff capability")
			}
			for _, method := range []string{claudeHandoffPrepare, claudeHandoffFinish} {
				if slices.Contains(channels[idx].Methods, method) != tc.want || p.methodAllowed(method) != tc.want {
					t.Errorf("%s declaration and admission must agree", method)
				}
				if newAppServerGatewayPolicy(p.router, appServerRuntimeCodexID).methodAllowed(method) {
					t.Fatal("Claude handoff must not be available for Codex")
				}
				if !tc.want {
					_, policyErr := p.validateClientFrame(websocket.TextMessage, claudeHandoffRequest(t, method, nil))
					if policyErr == nil || policyErr.data["reason"] != "handoff_unsupported" || !strings.Contains(policyErr.message, "更新") {
						t.Fatal("unsupported bridge must request a service update")
					}
				}
			}
		})
	}
}

func TestClaudeHandoffUsesAuthorizedDirectoryAndAllowlist(t *testing.T) {
	for _, target := range []string{"terminal", "desktop"} {
		t.Run(target, func(t *testing.T) {
			p, thread := claudeHandoffFixture(t)
			p.allowThread(thread)
			revision := uuid.NewString()
			params := map[string]any{"threadId": thread.id, "revision": revision, "target": target}
			if target == "terminal" {
				params["cwd"] = t.TempDir()
			} else {
				params["turnId"] = "notification-turn-1"
				params["force"] = true
				params["handoffId"] = uuid.NewString()
				params["input"] = []any{}
			}
			payload := claudeHandoffRequest(t, claudeHandoffPrepare, params)
			forwarded := mustValidateClientFrame(t, p, string(payload))
			got := decodeGatewayParamsForTest(t, forwarded)
			keys := []string{"threadId", "revision", "target", "cwd"}
			if _, ok := params["turnId"]; ok {
				keys = append(keys, "turnId")
			}
			assertGatewayParamsOnly(t, got, keys...)
			if got["threadId"] != thread.id || got["cwd"] != thread.cwd || got["revision"] != revision ||
				got["target"] != target || got["turnId"] != params["turnId"] {
				t.Fatal("wrong handoff parameters")
			}
		})
	}
}

func TestClaudeHandoffRejectsUnverifiedAndReadOnlyThreads(t *testing.T) {
	for _, tc := range []struct {
		name   string
		change func(*testing.T, *appServerGatewayAllowedThread)
		reason string
	}{
		{"read only", func(t *testing.T, th *appServerGatewayAllowedThread) { th.readOnlySubagent = true }, "read_only"},
		{"browse only", func(t *testing.T, th *appServerGatewayAllowedThread) { th.readOnlyBrowseScope = true }, "read_only"},
		{"push only", func(t *testing.T, th *appServerGatewayAllowedThread) { th.pushSeededOnly = true }, "read_only"},
		{"missing", func(t *testing.T, th *appServerGatewayAllowedThread) { th.cwdMissing = true }, "cwd_unavailable"},
		{"file", func(t *testing.T, th *appServerGatewayAllowedThread) {
			th.cwd = filepath.Join(th.cwd, "file")
			if err := os.WriteFile(th.cwd, nil, 0o600); err != nil {
				t.Fatal(err)
			}
		}, "cwd_unavailable"},
		{"changed scope", func(t *testing.T, th *appServerGatewayAllowedThread) { th.scopeID = "old" }, "cwd_unavailable"},
		{"unregistered", func(t *testing.T, th *appServerGatewayAllowedThread) { th.cwd = t.TempDir() }, "cwd_unavailable"},
		{"unknown", func(t *testing.T, th *appServerGatewayAllowedThread) {
			th.directInputKnown = false
			th.rawDirectInput = rawDirectInputUnknown
		}, "read_only"},
		{"held", func(t *testing.T, th *appServerGatewayAllowedThread) {
			th.canAcceptDirectInput = false
			th.rawDirectInput = rawDirectInputDeny
		}, "held_elsewhere"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, thread := claudeHandoffFixture(t)
			tc.change(t, &thread)
			p.allowThread(thread)
			params := map[string]any{"threadId": thread.id, "revision": uuid.NewString(), "target": "desktop"}
			rejected, policyErr := p.validateClientFrame(websocket.TextMessage, claudeHandoffRequest(t, claudeHandoffPrepare, params))
			if rejected != nil || policyErr == nil || policyErr.data["reason"] != tc.reason {
				t.Fatalf("expected %s, got %+v", tc.reason, policyErr)
			}
		})
	}
}

func TestClaudeHandoffRequiresLocalAuthorizationForPrepareAndFinish(t *testing.T) {
	p, thread := claudeHandoffFixture(t)
	p.allowThread(thread)
	other := newAppServerGatewayPolicy(p.router, appServerRuntimeClaudeID)
	for _, method := range []string{claudeHandoffPrepare, claudeHandoffFinish} {
		params := map[string]any{"threadId": thread.id, "revision": uuid.NewString(), "target": "terminal", "handoffId": uuid.NewString()}
		_, policyErr := other.validateClientFrame(websocket.TextMessage, claudeHandoffRequest(t, method, params))
		if policyErr == nil || policyErr.data["reason"] != "handoff_unauthorized" {
			t.Fatal("global reconnect cache alone must not authorize handoff")
		}
	}
}

func TestClaudeHandoffNewRestrictionsOverrideLocalGrant(t *testing.T) {
	p, thread := claudeHandoffFixture(t)
	p.allowThread(thread)
	other := newAppServerGatewayPolicy(p.router, appServerRuntimeClaudeID)
	thread.canAcceptDirectInput = false
	thread.rawDirectInput = rawDirectInputDeny
	other.allowThread(thread)
	params := map[string]any{"threadId": thread.id, "revision": uuid.NewString(), "target": "terminal"}
	_, policyErr := p.validateClientFrame(websocket.TextMessage, claudeHandoffRequest(t, claudeHandoffPrepare, params))
	if policyErr == nil || policyErr.data["reason"] != "held_elsewhere" {
		t.Fatal("an updated holder on another connection must invalidate the previous grant")
	}
}

func TestClaudeHandoffFinishAfterExternalHolderAppears(t *testing.T) {
	p, thread := claudeHandoffFixture(t)
	thread.canAcceptDirectInput = false
	thread.rawDirectInput = rawDirectInputDeny
	p.allowThread(thread)
	handoffID := uuid.NewString()
	params := map[string]any{"threadId": thread.id, "handoffId": handoffID, "cwd": t.TempDir()}
	forwarded := mustValidateClientFrame(t, p, string(claudeHandoffRequest(t, claudeHandoffFinish, params)))
	got := decodeGatewayParamsForTest(t, forwarded)
	assertGatewayParamsOnly(t, got, "threadId", "handoffId")
	if got["threadId"] != thread.id || got["handoffId"] != handoffID {
		t.Fatal("finish must keep both IDs")
	}
}

func TestClaudeHandoffValidatesRequestShape(t *testing.T) {
	p, thread := claudeHandoffFixture(t)
	p.allowThread(thread)
	for _, tc := range []struct {
		key   string
		value any
	}{
		{"threadId", "malformed-id"}, {"revision", nil}, {"revision", uuid.Nil.String()},
		{"target", "new-session"}, {"turnId", nil}, {"turnId", ""}, {"turnId", "spoof\nid"},
		{"turnId", strings.Repeat("a", 257)}, {"handoffId", "invalid"},
	} {
		params := map[string]any{"threadId": thread.id, "revision": uuid.NewString(), "target": "desktop", tc.key: tc.value}
		method := claudeHandoffPrepare
		if tc.key == "handoffId" {
			method = claudeHandoffFinish
		}
		_, policyErr := p.validateClientFrame(websocket.TextMessage, claudeHandoffRequest(t, method, params))
		if policyErr == nil || policyErr.data["reason"] != "invalid_handoff" {
			t.Fatalf("invalid %s must fail before forwarding", tc.key)
		}
	}
}

func TestClaudeHandoffGlobalProjectionAndRead(t *testing.T) {
	p, thread := claudeHandoffFixture(t)
	mustValidateClientFrame(t, p, `{"id":17,"method":"thread/list","params":{}}`)
	row := fmt.Sprintf(`{"id":%q,"cwd":%q,"claudeProvider":"customEndpoint","claudeDesktopHistoryVisible":false,"canAcceptDirectInput":true,"claudeHandoff":{"revision":%q}}`, thread.id, thread.cwd, uuid.NewString())
	list := []byte(`{"id":17,"result":{"data":[` + row + `],"nextCursor":null}}`)
	got, forward, policyErr := p.observeUpstreamFrame(websocket.TextMessage, list)
	if !forward || policyErr != nil || !bytes.Contains(got, []byte(`"claudeProvider":"customEndpoint"`)) ||
		!bytes.Contains(got, []byte(`"claudeDesktopHistoryVisible":false`)) || bytes.Contains(got, []byte("claudeHandoff")) {
		t.Fatal("global list must retain only the provider classification and history visibility")
	}
	mustValidateClientFrame(t, p, fmt.Sprintf(`{"id":18,"method":"thread/read","params":{"threadId":%q}}`, thread.id))
	read := []byte(`{"id":18,"result":{"thread":` + row + `}}`)
	got, forward, policyErr = p.observeUpstreamFrame(websocket.TextMessage, read)
	if !forward || policyErr != nil || !bytes.Contains(got, []byte(`"claudeHandoff"`)) {
		t.Fatal("thread/read must retain the live handoff status")
	}
	unsafe := map[string]json.RawMessage{
		"claudeProvider":              json.RawMessage(`"free-form"`),
		"claudeDesktopHistoryVisible": json.RawMessage(`"true"`),
	}
	if len(globalThreadSummary(appServerRuntimeClaudeID, unsafe)) != 0 {
		t.Fatal("global list must not project arbitrary metadata")
	}
}
