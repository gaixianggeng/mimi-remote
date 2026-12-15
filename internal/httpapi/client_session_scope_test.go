package httpapi

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gorilla/websocket"
)

const (
	scopeOne   = `{"enabled":["codex"],"selection":"all","revision":1}`
	scopeTwo   = `{"enabled":["codex","claude","agy","deepseek"],"selection":"agy","revision":2}`
	scopeThree = `{"enabled":["claude"],"selection":"claude","revision":3}`
)

func sessionScopeRequest(body string) *http.Request {
	req := httptest.NewRequest(http.MethodPost, "http://localhost/api/client/session-scope", strings.NewReader(body))
	req.Header = clientPresenceRequest("iphone", testClientInstance, "").Header
	req.Header.Set("Content-Type", "application/json")
	return req
}

func postSessionScope(t *testing.T, handler http.Handler, body string) {
	t.Helper()
	res := httptest.NewRecorder()
	handler.ServeHTTP(res, sessionScopeRequest(body))
	if res.Code != http.StatusOK || strings.TrimSpace(res.Body.String()) != `{"ok":true}` {
		t.Fatalf("上报时不能泄露在线状态或旧筛选：%d %s", res.Code, res.Body.String())
	}
}

func TestClientSessionScopeOrderingAndCleanup(t *testing.T) {
	server := newTestServer(t)
	r := server.router
	t.Cleanup(r.Shutdown)
	postSessionScope(t, server.handler, scopeTwo)
	postSessionScope(t, server.handler, scopeOne)
	if snapshot := r.clients.snapshot(); len(snapshot.Clients) != 0 || snapshot.UnidentifiedConnections != 0 {
		t.Fatalf("上报偏好不应产生在线客户端: %+v", snapshot)
	}

	req := clientPresenceRequest("iphone", testClientInstance, "client-codex")
	req.Header.Set(clientSessionScopeHeader, scopeOne)
	closeFirst := r.trackConnectedClient(req, "codex")
	initial := r.clients.snapshot()
	if len(initial.Clients) != 1 || initial.Clients[0].SessionScope == nil || initial.Clients[0].SessionScope.Selection != "agy" ||
		!slices.Equal(initial.Clients[0].Runtimes, []string{"codex"}) {
		t.Fatalf("握手覆盖了较新筛选，或混淆了真实连接: %+v", initial)
	}

	postSessionScope(t, server.handler, scopeThree)
	postSessionScope(t, server.handler, scopeTwo)
	postSessionScope(t, server.handler, strings.Replace(scopeThree, `"selection":"claude"`, `"selection":"all"`, 1))
	closeSecond := r.trackConnectedClient(req, "deepseek")
	closeFirst()
	current := r.clients.snapshot()
	if len(current.Clients) != 1 || current.Clients[0].SessionScope == nil || current.Clients[0].SessionScope.Selection != "claude" ||
		current.Clients[0].SessionScope.Revision != 3 || initial.Clients[0].SessionScope.Revision != 2 {
		t.Fatalf("旧请求或另一通道错误修改筛选: %+v", current)
	}
	raw, err := json.Marshal(current)
	if err != nil || !strings.Contains(string(raw), `"session_scope":`+scopeThree) || strings.Contains(string(raw), testClientInstance) {
		t.Fatalf("本机响应字段不符: %s, %v", raw, err)
	}

	closeSecond()
	req.Header.Del(clientSessionScopeHeader)
	defer r.trackConnectedClient(req, "codex")()
	fresh := r.clients.snapshot()
	if len(fresh.Clients) != 1 || fresh.Clients[0].SessionScope != nil {
		t.Fatal("最后一条连接退出后不得继承旧偏好")
	}
}

func TestClientSessionScopeHandshakeAndLiveUpdate(t *testing.T) {
	server := newTestServer(t)
	r := server.router
	t.Cleanup(r.Shutdown)
	httpServer := httptest.NewServer(server.handler)
	t.Cleanup(httpServer.Close)
	headers := clientPresenceRequest("iphone", testClientInstance, "").Header
	headers.Set(clientSessionScopeHeader, scopeOne)
	conn, _, err := websocket.DefaultDialer.Dial(wsURL(httpServer.URL, "/api/harness/ws"), headers)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	waitForClientRuntimes(t, r, "deepseek")
	first := r.clients.snapshot().Clients[0].SessionScope
	if first == nil || first.Revision != 1 {
		t.Fatal("握手未立即携带筛选")
	}
	postSessionScope(t, server.handler, scopeTwo)
	current := r.clients.snapshot().Clients[0].SessionScope
	if current == nil || current.Selection != "agy" || !slices.Equal(current.Enabled, []string{"codex", "claude", "agy", "deepseek"}) {
		t.Fatalf("无需重连即可更新筛选: %+v", current)
	}
}

func TestClientSessionScopeAccessAndValidation(t *testing.T) {
	server := newTestServerWithConfig(t, func(cfg *config.Config) {
		cfg.DevInsecure = true
		cfg.Auth.AllowQueryToken = true
	})
	t.Cleanup(server.router.Shutdown)
	for _, tc := range []struct {
		name   string
		edit   func(*http.Request)
		status int
	}{
		{"no-bearer", func(req *http.Request) { req.Header.Del("Authorization") }, 401},
		{"query", func(req *http.Request) {
			req.Header.Del("Authorization")
			req.URL.RawQuery = "token=" + testToken
		}, 401},
		{"read", func(req *http.Request) { req.Method = http.MethodGet }, 405},
		{"origin", func(req *http.Request) { req.Header.Set("Origin", "https://example.invalid") }, 403},
		{"bad-instance", func(req *http.Request) { req.Header.Set("X-Mimi-Client-Instance", "not-a-uuid") }, 400},
		{"bad-platform", func(req *http.Request) { req.Header.Set("X-Mimi-Client-Platform", "legacy") }, 400},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := sessionScopeRequest(scopeTwo)
			tc.edit(req)
			res := httptest.NewRecorder()
			server.handler.ServeHTTP(res, req)
			if res.Code != tc.status {
				t.Fatalf("status=%d want=%d", res.Code, tc.status)
			}
		})
	}

	for _, body := range []string{
		`{"enabled":[],"selection":"all","revision":1}`,
		`{"enabled":["unknown"],"selection":"all","revision":1}`,
		`{"enabled":["codex","codex"],"selection":"all","revision":1}`,
		`{"enabled":["codex"],"selection":"claude","revision":1}`,
		`{"enabled":["codex"],"selection":"all","revision":0}`,
		`{"enabled":["codex"],"selection":"all","revision":2.5}`,
		`{"enabled":["codex"],"selection":"all","revision":1,"extra":"invalid"}`,
		scopeOne + scopeOne,
	} {
		res := httptest.NewRecorder()
		server.handler.ServeHTTP(res, sessionScopeRequest(body))
		if res.Code != 400 {
			t.Fatalf("接受非法筛选 %s，HTTP %d", body, res.Code)
		}
		req := clientPresenceRequest("iphone", testClientInstance, "client-codex")
		req.Header.Set(clientSessionScopeHeader, body)
		release := server.router.trackConnectedClient(req, "codex")
		if got := server.router.clients.snapshot(); len(got.Clients) != 1 || got.Clients[0].SessionScope != nil {
			t.Fatalf("非法握手筛选不得影响建连或出现在列表中: %+v", got)
		}
		release()
	}
	large := sessionScopeRequest(scopeOne + strings.Repeat(" ", 4096))
	large.ContentLength = -1
	res := httptest.NewRecorder()
	server.handler.ServeHTTP(res, large)
	if res.Code != 413 {
		t.Fatalf("分块超限请求 status=%d", res.Code)
	}
	query := clientPresenceRequest("iphone", testClientInstance, "client-codex")
	query.Header.Del("Authorization")
	query.URL.RawQuery += "&token=" + testToken
	query.Header.Set(clientSessionScopeHeader, scopeOne)
	defer server.router.trackConnectedClient(query, "codex")()
	if got := server.router.clients.snapshot(); len(got.Clients) != 1 || got.Clients[0].SessionScope != nil {
		t.Fatal("query 凭据不能提交筛选，原有连接语义须保留")
	}
}

func TestClientSessionScopePendingLimitAndExpiry(t *testing.T) {
	r := &Router{}
	r.cfg.Auth.Token = testToken
	scope := &clientSessionScope{Enabled: []string{"codex"}, Selection: "all", Revision: 1}
	for i := range 40 {
		instance := fmt.Sprintf("12345678-1234-4234-8234-%012d", i)
		key := connectedClientInstance(clientPresenceRequest("iphone", instance, "").Header)
		r.clients.reportScope(key, scope)
	}
	if len(r.clients.pendingScopes) != 32 || len(r.clients.snapshot().Clients) != 0 {
		t.Fatal("暂存应有上限且不应使客户端上线")
	}
	req := clientPresenceRequest("iphone", testClientInstance, "client-codex")
	key := connectedClientInstance(req.Header)
	r.clients.reportScope(key, scope)
	pending := r.clients.pendingScopes[key]
	pending.expiresAt = time.Now().Add(-time.Second)
	r.clients.pendingScopes[key] = pending
	defer r.trackConnectedClient(req, "codex")()
	if got := r.clients.snapshot(); len(got.Clients) != 1 || got.Clients[0].SessionScope != nil {
		t.Fatal("过期筛选不应被带入新连接")
	}
}
