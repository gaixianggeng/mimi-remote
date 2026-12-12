package httpapi

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gorilla/websocket"
)

func TestClaudeGatewaySkillsListBindsCanonicalCWD(t *testing.T) {
	fixture := t.TempDir()
	receivedPath := filepath.Join(fixture, "received.jsonl")
	responsePath := filepath.Join(fixture, "response.json")
	bridge := writeTestBridge(t, fmt.Sprintf(`#!/bin/sh
while IFS= read -r line; do
  printf '%%s\n' "$line" >> %q
  case "$line" in
  *'"method":"skills/list"'*)
    cat %q
    ;;
  esac
done
`, receivedPath, responsePath))
	for suffix, body := range map[string]string{
		".version":      "mimi-claude-adapter 0.3.0",
		".capabilities": `{"methods":["skills/list","thread/list"]}`,
	} {
		if err := os.WriteFile(bridge+suffix, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	upstreamURL, _, _ := fakeAppServerUpstream(t, nil)
	handler, projectDir := appServerGatewayRouterFixtureWithConfig(t, upstreamURL, func(cfg *config.Config) {
		cfg.Claude.Enabled = true
		cfg.Claude.BridgeBin = bridge
	})
	target, err := filepath.EvalSymlinks(projectDir)
	if err != nil {
		t.Fatal(err)
	}
	alias := filepath.Join(t.TempDir(), "project-alias")
	if err := os.Symlink(target, alias); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, authedRequest(t, http.MethodPost, "/api/workspaces/resolve", workspaceResolveRequest{Path: alias}))
	if recorder.Code != http.StatusOK {
		t.Fatalf("resolve project alias: %d %s", recorder.Code, recorder.Body.String())
	}
	resolvedPath := decodeJSON(t, recorder)["workspace"].(map[string]any)["path"]
	if resolvedPath != target {
		t.Fatalf("alias resolved to %v, want %s", resolvedPath, target)
	}
	response := fmt.Sprintf(`{"jsonrpc":"2.0","id":91,"result":{"data":[{"cwd":%q,"skills":[],"errors":[]}]}}`+"\n", target)
	if err := os.WriteFile(responsePath, []byte(response), 0o600); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(handler)
	defer server.Close()
	conn := dialAuthedGatewayRuntime(t, server.URL, "claude")
	defer conn.Close()
	request := fmt.Sprintf(`{"id":91,"method":"skills/list","params":{"cwds":[%q],"cwd":%q,"forceReload":true,"perCwdExtraUserRoots":[{"cwd":%q,"extraUserRoots":[%q]}]}}`,
		alias, t.TempDir(), alias, t.TempDir())
	if err := conn.WriteMessage(websocket.TextMessage, []byte(request)); err != nil {
		t.Fatal(err)
	}
	forwarded := decodeGatewayParamsForTest(t, readTestFileLineEventually(t, receivedPath, `"skills/list"`))
	assertGatewayParamsOnly(t, forwarded, "cwds", "forceReload")
	cwds, ok := forwarded["cwds"].([]any)
	if !ok || len(cwds) != 1 || cwds[0] != target || forwarded["forceReload"] != true {
		t.Fatalf("Claude skills must bind the canonical authorized CWD: %v", forwarded)
	}
	var reply struct {
		Result struct {
			Data []struct{ CWD string }
		}
	}
	if err := json.Unmarshal(readGatewayRaw(t, conn), &reply); err != nil {
		t.Fatal(err)
	}
	if len(reply.Result.Data) != 1 || reply.Result.Data[0].CWD != resolvedPath {
		t.Fatalf("skills response CWD must match authorized workspace resolution: %+v", reply.Result.Data)
	}

	outside := t.TempDir()
	escape := filepath.Join(target, "skills-cwd-escape")
	if err := os.Symlink(outside, escape); err != nil {
		t.Fatal(err)
	}
	rejected := []struct{ params, message string }{
		{fmt.Sprintf(`{"cwds":[%q]}`, outside), "allowlist"},
		{fmt.Sprintf(`{"cwds":[%q]}`, escape), "allowlist"},
		{fmt.Sprintf(`{"cwds":[%q,%q]}`, alias, outside), "只能包含一个"},
		{fmt.Sprintf(`{"cwds":[%q],"forceReload":"true"}`, alias), "布尔值"},
	}
	for index, test := range rejected {
		request := fmt.Sprintf(`{"id":%d,"method":"skills/list","params":%s}`, 92+index, test.params)
		if err := conn.WriteMessage(websocket.TextMessage, []byte(request)); err != nil {
			t.Fatal(err)
		}
		if got := readGatewayError(t, conn); !strings.Contains(got.message, test.message) {
			t.Fatalf("expected %s for %s, got %+v", test.message, test.params, got)
		}
	}
}

func TestClaudeSkillsListRequiresSDKDeclaration(t *testing.T) {
	cases := []struct {
		name   string
		bridge func(*testing.T) string
		want   bool
	}{
		{"legacy", func(t *testing.T) string { return writeTestBridgeWithVersion(t, "alleycat-claude-bridge 0.2.15") }, false},
		{"previous SDK", func(t *testing.T) string { return writeTestAdapterBridge(t, `{"methods":["slashCommand/list"]}`) }, false},
		{"SDK with skills", func(t *testing.T) string {
			return writeTestAdapterBridge(t, `{"methods":["slashCommand/list","skills/list"]}`)
		}, true},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			bridge := test.bridge(t)
			upstreamURL, _, _ := fakeAppServerUpstream(t, nil)
			handler, projectDir := appServerGatewayRouterFixtureWithConfig(t, upstreamURL, func(cfg *config.Config) {
				cfg.Claude.Enabled = true
				cfg.Claude.BridgeBin = bridge
			})
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, authedRequest(t, http.MethodGet, "/api/app-server/config", nil))
			channels := decodeJSON(t, rec)["channels"].([]any)
			if !containsAnyString(channels[0].(map[string]any)["methods"].([]any), "skills/list") {
				t.Fatal("Codex skills/list must remain available")
			}
			if got := containsAnyString(channels[1].(map[string]any)["methods"].([]any), "skills/list"); got != test.want {
				t.Fatalf("Claude skills/list advertised=%t, want %t", got, test.want)
			}
			if test.want {
				return
			}
			server := httptest.NewServer(handler)
			defer server.Close()
			conn := dialAuthedGatewayRuntime(t, server.URL, "claude")
			defer conn.Close()
			request := fmt.Sprintf(`{"id":91,"method":"skills/list","params":{"cwds":[%q]}}`, projectDir)
			if err := conn.WriteMessage(websocket.TextMessage, []byte(request)); err != nil {
				t.Fatal(err)
			}
			if got := readGatewayError(t, conn); !strings.Contains(got.message, "method 不允许：skills/list") {
				t.Fatalf("unsupported bridge should be rejected before forwarding: %+v", got)
			}
		})
	}
}

func TestAppServerGatewaySkillsListUsesSingleAuthorizedCWD(t *testing.T) {
	if _, ok := appServerAllowedMethods["skills/list"]; !ok {
		t.Fatal("Codex gateway allowlist 应包含 skills/list")
	}

	upstreamURL, received, _ := fakeAppServerUpstream(t, nil)
	handler, projectDir := appServerGatewayRouterFixture(t, upstreamURL)
	server := httptest.NewServer(handler)
	defer server.Close()
	conn := dialAuthedGateway(t, server.URL)
	defer conn.Close()

	payload, err := json.Marshal(map[string]any{
		"id":     71,
		"method": "skills/list",
		"params": map[string]any{
			"cwds":        []any{projectDir},
			"forceReload": true,
			"unsafe":      "drop-me",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := conn.WriteMessage(websocket.TextMessage, payload); err != nil {
		t.Fatal(err)
	}

	select {
	case forwarded := <-received:
		params := decodeGatewayParamsForTest(t, forwarded)
		assertGatewayParamsOnly(t, params, "cwds", "forceReload")
		cwds, ok := params["cwds"].([]any)
		if !ok || len(cwds) != 1 || cwds[0] != projectDir {
			t.Fatalf("skills/list 只能转发一个授权 cwd：%v", params)
		}
		if forceReload, ok := params["forceReload"].(bool); !ok || !forceReload {
			t.Fatalf("forceReload 应保留布尔值：%v", params)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("fake upstream 未收到 skills/list")
	}
}

func TestAppServerGatewaySkillsListRejectsUnsafeScopes(t *testing.T) {
	upstreamURL, received, _ := fakeAppServerUpstream(t, nil)
	handler, projectDir := appServerGatewayRouterFixture(t, upstreamURL)
	server := httptest.NewServer(handler)
	defer server.Close()

	cases := []struct {
		name   string
		params map[string]any
		want   string
	}{
		{name: "missing", params: map[string]any{}, want: "cwds"},
		{name: "multiple", params: map[string]any{"cwds": []any{projectDir, projectDir}}, want: "只能包含一个"},
		{name: "outside", params: map[string]any{"cwds": []any{t.TempDir()}}, want: "allowlist"},
		{name: "bad force", params: map[string]any{"cwds": []any{projectDir}, "forceReload": "true"}, want: "布尔值"},
	}

	for index, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			conn := dialAuthedGateway(t, server.URL)
			defer conn.Close()
			payload, err := json.Marshal(map[string]any{"id": 80 + index, "method": "skills/list", "params": tc.params})
			if err != nil {
				t.Fatal(err)
			}
			if err := conn.WriteMessage(websocket.TextMessage, payload); err != nil {
				t.Fatal(err)
			}
			raw := readGatewayRaw(t, conn)
			if !strings.Contains(string(raw), tc.want) {
				t.Fatalf("错误应包含 %q，got=%s", tc.want, raw)
			}
			assertNoUpstreamFrame(t, received)
		})
	}
}
