package httpapi

import (
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

func TestAgyChannelConfigGatesTurnSteerByAdapterCapabilities(t *testing.T) {
	fakeAgyBin, err := os.Executable()
	if err != nil {
		t.Fatalf("resolve test executable: %v", err)
	}
	newRouter := func() *Router {
		return &Router{
			cfg: config.Config{
				Listen: "127.0.0.1:8787",
				Agy: config.AgyConfig{
					Enabled:               true,
					AdapterBin:            "mimi-agy-adapter",
					MaxConcurrentSessions: 3,
					Env: map[string]string{
						agybridge.AgyBinaryEnvKey: fakeAgyBin,
					},
				},
			},
			agyAdapter: newAgyAdapterSupervisor(),
		}
	}

	t.Run("advertises turn/steer when adapter declares it", func(t *testing.T) {
		router := newRouter()
		router.setAgyAdapterProbe(agyAdapterProbe{
			Status:    "ready",
			Path:      "/opt/mimi/mimi-agy-adapter",
			Version:   "0.1.0",
			Healthy:   true,
			CheckedAt: time.Now().UTC(),
			Capabilities: &agybridge.AdapterCapabilities{
				Name:    "mimi-agy-adapter",
				Version: "0.1.0",
				Methods: []string{"initialize", "initialized", "thread/list", "thread/start", "turn/start", "turn/steer", "turn/interrupt"},
			},
		})
		ch := router.agyChannelConfig(httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil))
		if !slices.Contains(ch.Methods, "turn/steer") {
			t.Fatalf("expected turn/steer in agy methods, got %v", ch.Methods)
		}
	})

	t.Run("omits turn/steer for legacy adapter without turn/steer capability", func(t *testing.T) {
		router := newRouter()
		router.setAgyAdapterProbe(agyAdapterProbe{
			Status:    "ready",
			Path:      "/opt/mimi/mimi-agy-adapter",
			Version:   "0.1.0",
			Healthy:   true,
			CheckedAt: time.Now().UTC(),
			Capabilities: &agybridge.AdapterCapabilities{
				Name:    "mimi-agy-adapter",
				Version: "0.1.0",
				Methods: []string{"initialize", "initialized", "thread/list", "thread/start", "turn/start", "turn/interrupt"},
			},
		})
		ch := router.agyChannelConfig(httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil))
		if slices.Contains(ch.Methods, "turn/steer") {
			t.Fatalf("legacy agy adapter must not advertise turn/steer: %v", ch.Methods)
		}
	})

	t.Run("fails closed without turn/steer when probe capabilities are missing", func(t *testing.T) {
		router := newRouter()
		router.setAgyAdapterProbe(agyAdapterProbe{
			Status:    "agy_auth_unknown",
			Healthy:   false,
			CheckedAt: time.Now().UTC(),
		})
		ch := router.agyChannelConfig(httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil))
		if slices.Contains(ch.Methods, "turn/steer") {
			t.Fatalf("unhealthy agy probe must not advertise turn/steer: %v", ch.Methods)
		}
	})
}

func TestAgyGatewayPolicyAllowsAndSanitizesTurnSteer(t *testing.T) {
	projectDir := t.TempDir()
	outsideDir := t.TempDir()
	registry, err := projects.NewRegistry([]config.ProjectConfig{
		{ID: "proj-1", Name: "Demo", Path: projectDir},
	})
	if err != nil {
		t.Fatalf("new project registry: %v", err)
	}
	router := &Router{
		cfg: config.Config{
			Projects: []config.ProjectConfig{
				{ID: "proj-1", Name: "Demo", Path: projectDir},
			},
			Agy: config.AgyConfig{Enabled: true},
		},
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
	}
	policy := newAppServerGatewayPolicy(router, appServerRuntimeAgyID)

	// 1) 未授权会话拒绝 turn/steer
	unauthReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "turn/steer",
		"params": map[string]any{
			"threadId":       "sess-unauth",
			"expectedTurnId": "sess-unauth:turn:1",
			"input":          []map[string]any{{"type": "text", "text": "steer"}},
		},
	})
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, unauthReq); policyErr == nil {
		t.Fatal("expected unauthorized thread turn/steer to be rejected")
	}

	// 2) 授权可写会话放行并净化非白名单字段
	policy.allowThread(appServerGatewayAllowedThread{
		id:                   "sess-agy-steer",
		runtimeID:            appServerRuntimeAgyID,
		cwd:                  projectDir,
		scopeID:              "proj-1",
		canAcceptDirectInput: true,
		directInputKnown:     true,
		readOnly:             false,
	})
	validReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"method":  "turn/steer",
		"params": map[string]any{
			"threadId":            "sess-agy-steer",
			"expectedTurnId":      "sess-agy-steer:turn:1",
			"clientUserMessageId": "client-steer-1",
			"input":               []map[string]any{{"type": "text", "text": "change plan"}},
			"model":               "gemini-4-neon-xhigh",
			"effort":              "high",
		},
	})
	forwarded, policyErr := policy.validateClientFrame(websocket.TextMessage, validReq)
	if policyErr != nil {
		t.Fatalf("expected valid agy turn/steer to be allowed, got %+v", policyErr)
	}
	var forwardedFrame struct {
		Params map[string]any `json:"params"`
	}
	if err := json.Unmarshal(forwarded, &forwardedFrame); err != nil {
		t.Fatalf("unmarshal forwarded turn/steer: %v", err)
	}
	if _, leaked := forwardedFrame.Params["model"]; leaked {
		t.Fatalf("turn/steer must strip model: %+v", forwardedFrame.Params)
	}
	if _, leaked := forwardedFrame.Params["effort"]; leaked {
		t.Fatalf("turn/steer must strip effort: %+v", forwardedFrame.Params)
	}
	if forwardedFrame.Params["expectedTurnId"] != "sess-agy-steer:turn:1" {
		t.Fatalf("expected expectedTurnId preserved, got %+v", forwardedFrame.Params)
	}

	// 3) 越权 mention 路径拒绝
	outsideMentionReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      3,
		"method":  "turn/steer",
		"params": map[string]any{
			"threadId":       "sess-agy-steer",
			"expectedTurnId": "sess-agy-steer:turn:1",
			"input":          []map[string]any{{"type": "mention", "name": "secret", "path": filepath.Join(outsideDir, "secret.txt")}},
		},
	})
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, outsideMentionReq); policyErr == nil {
		t.Fatal("expected out-of-scope mention in agy turn/steer to be rejected")
	}

	// 4) 电脑端占用会话拒绝 turn/steer 且给出占用提示
	policy.allowThread(appServerGatewayAllowedThread{
		id:                   "sess-agy-busy",
		runtimeID:            appServerRuntimeAgyID,
		cwd:                  projectDir,
		scopeID:              "proj-1",
		canAcceptDirectInput: true,
		directInputKnown:     true,
		readOnly:             false,
	})
	reqID := json.RawMessage(`10`)
	if err := policy.rememberPendingThreadRequest(&reqID, appServerGatewayPendingThreadRequest{
		method:   "thread/read",
		threadID: "sess-agy-busy",
	}); err != nil {
		t.Fatal(err)
	}
	busyRead, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      10,
		"result": map[string]any{
			"thread": map[string]any{
				"id":                   "sess-agy-busy",
				"cwd":                  projectDir,
				"canAcceptDirectInput": false,
				"claudeOwner": map[string]any{
					"entrypoint": "desktop",
					"kind":       "desktop",
					"status":     "busy",
				},
			},
		},
	})
	var busyFrame appServerGatewayFrame
	_ = json.Unmarshal(busyRead, &busyFrame)
	if _, forward, policyErr := policy.finishUpstreamThreadResponse(busyRead, busyFrame); !forward || policyErr != nil {
		t.Fatalf("expected busy thread/read to succeed: forward=%v err=%+v", forward, policyErr)
	}
	busyReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      4,
		"method":  "turn/steer",
		"params": map[string]any{
			"threadId":       "sess-agy-busy",
			"expectedTurnId": "sess-agy-busy:turn:1",
			"input":          []map[string]any{{"type": "text", "text": "steer while desktop holds"}},
		},
	})
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, busyReq); policyErr == nil {
		t.Fatal("expected turn/steer to be rejected while desktop holds agy session")
	} else if !strings.Contains(policyErr.message, "电脑端其他进程") {
		t.Fatalf("expected desktop-owner guidance in error, got %q", policyErr.message)
	}
}
