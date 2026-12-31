package httpapi

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gorilla/websocket"
)

const (
	testClientInstance = "12345678-1234-4234-8234-123456789abc"
	testLegacyClient   = "AAAAAAAA222243338444555555555555"
)

func clientPresenceRequest(platform, instance, session string) *http.Request {
	req := httptest.NewRequest(http.MethodGet, "http://localhost/api/app-server/ws?session="+session, nil)
	req.Header.Set("Authorization", "Bearer "+testToken)
	req.Header.Set("X-Mimi-Client-Instance", instance)
	req.Header.Set("X-Mimi-Client-Platform", platform)
	return req
}

func TestConnectedClientsAggregateAndReleaseOnlyOwnConnection(t *testing.T) {
	r := &Router{}
	r.cfg.Auth.Token = testToken
	open := func(runtime string) func() {
		return r.trackConnectedClient(clientPresenceRequest("ipad", testClientInstance, "test-"+runtime), runtime)
	}
	first := open("codex")
	second := open("codex")
	claude := open("claude")
	agy := open("agy")
	harness := open("deepseek")
	other := r.trackConnectedClient(clientPresenceRequest("ipad", testInstallationID, "other-codex"), "codex")
	initial := r.clients.snapshot()
	if len(initial.Clients) != 2 || initial.UnidentifiedConnections != 0 || initial.Clients[0].ID != 1 || initial.Clients[1].ID != 2 {
		t.Fatalf("应按应用实例而非通道或平台计数: %+v", initial)
	}
	if got := initial.Clients[0]; got.Platform != "ipad" || got.ConnectedAt.IsZero() || !slices.Equal(got.Runtimes, []string{"codex", "claude", "agy", "deepseek"}) {
		t.Fatalf("通道归并错误: %+v", got)
	}
	first()
	first()
	other()
	agy()
	claude()
	current := r.clients.snapshot()
	if len(current.Clients) != 1 || current.Clients[0].ID != 1 || current.Clients[0].ConnectedAt != initial.Clients[0].ConnectedAt ||
		!slices.Equal(current.Clients[0].Runtimes, []string{"codex", "deepseek"}) {
		t.Fatalf("旧连接退出不应移除新连接或重置在线时间: %+v", current)
	}
	second()
	harness()
	if got := r.clients.snapshot(); len(got.Clients) != 0 || got.Clients == nil {
		t.Fatalf("最后一条连接结束后必须返回空数组: %+v", got)
	}
}

func TestConnectedClientsExcludeProbesAndUnauthenticatedRequests(t *testing.T) {
	r := &Router{}
	r.cfg.Auth.Token = testToken
	r.cfg.DevInsecure = true
	for _, input := range []struct{ session, runtime string }{
		{"", "codex"}, {"", "claude"}, {"test-claude-probe", "claude"}, {"test-agy-probe", "agy"},
	} {
		req := clientPresenceRequest("iphone", testClientInstance, input.session)
		defer r.trackConnectedClient(req, input.runtime)()
	}
	unauthenticated := clientPresenceRequest("iphone", testClientInstance, "test-codex")
	unauthenticated.Header.Del("Authorization")
	defer r.trackConnectedClient(unauthenticated, "codex")()
	defer r.trackConnectedClient(unauthenticated, "deepseek")()
	if got := r.clients.snapshot(); len(got.Clients) != 0 || got.UnidentifiedConnections != 0 {
		t.Fatalf("不应计入本机查询、连接探针或免鉴权请求: %+v", got)
	}
}

func TestConnectedClientsLegacyAndUnidentified(t *testing.T) {
	r := &Router{}
	r.cfg.Auth.Token = testToken
	codex := clientPresenceRequest("", "", testLegacyClient+"-codex")
	defer r.trackConnectedClient(codex, "codex")()
	defer r.trackConnectedClient(clientPresenceRequest("", "", strings.ToLower(testLegacyClient)+"-claude"), "claude")()
	oldStream := r.trackConnectedClient(clientPresenceRequest("", "", ""), "deepseek")
	malformed := r.trackConnectedClient(clientPresenceRequest("arbitrary", "private", "other"), "agy")
	snapshot := r.clients.snapshot()
	if len(snapshot.Clients) != 1 || snapshot.Clients[0].Platform != "legacy" ||
		!slices.Equal(snapshot.Clients[0].Runtimes, []string{"codex", "claude"}) || snapshot.UnidentifiedConnections != 2 {
		t.Fatalf("旧客户端和无法归属的连接没有分开计数: %+v", snapshot)
	}
	if strings.Contains(redactedRequestURI(codex.URL), testLegacyClient) {
		t.Fatal("日志和中继诊断不能包含原始会话名")
	}
	oldStream()
	malformed()
	if r.clients.snapshot().UnidentifiedConnections != 0 {
		t.Fatal("无法归属的连接关闭后应清零")
	}
}

func TestConnectedClientsConcurrentLifecycle(t *testing.T) {
	r := &Router{}
	r.cfg.Auth.Token = testToken
	req := clientPresenceRequest("mac", testClientInstance, "test-claude")
	closeFirst := r.trackConnectedClient(req, "claude")
	var wg sync.WaitGroup
	for range 32 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer r.trackConnectedClient(req, "claude")()
			if got := r.clients.snapshot(); len(got.Clients) != 1 || got.Clients[0].ID != 1 {
				t.Errorf("并发读取出现重复实例: %+v", got)
			}
		}()
	}
	wg.Wait()
	closeFirst()
	if len(r.clients.snapshot().Clients) != 0 {
		t.Fatal("并发断开后仍残留客户端")
	}
}

func TestConnectedClientsLocalReadBoundary(t *testing.T) {
	r := &Router{}
	r.cfg.Auth.Token = testToken
	mux := http.NewServeMux()
	r.registerLocalDiagnostics(mux, localDiagnosticTestToken)
	defer r.trackConnectedClient(clientPresenceRequest("iphone", testClientInstance, testLegacyClient+"-codex"), "codex")()

	for _, tc := range []struct {
		name, method, token, remote, origin string
		status                              int
	}{
		{"success", "GET", localDiagnosticTestToken, "127.0.0.1:443", "", 200},
		{"paired-over-loopback", "GET", testToken, "127.0.0.1:443", "", 401},
		{"query-only", "GET", "", "127.0.0.1:443", "", 401},
		{"remote", "GET", localDiagnosticTestToken, "192.0.2.1:443", "", 403},
		{"browser", "GET", localDiagnosticTestToken, "127.0.0.1:443", "http://localhost", 403},
		{"write", "POST", localDiagnosticTestToken, "127.0.0.1:443", "", 405},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(tc.method, "http://localhost/api/local/diagnostics/clients", nil)
			req.RemoteAddr = tc.remote
			if tc.token != "" {
				req.Header.Set("Authorization", "Bearer "+tc.token)
			} else {
				req.URL.RawQuery = "token=" + localDiagnosticTestToken
			}
			req.Header.Set("Origin", tc.origin)
			res := httptest.NewRecorder()
			mux.ServeHTTP(res, req)
			if res.Code != tc.status {
				t.Fatalf("status = %d, want %d", res.Code, tc.status)
			}
			if tc.status != http.StatusOK {
				return
			}
			var got connectedClientSnapshot
			if err := json.Unmarshal(res.Body.Bytes(), &got); err != nil || len(got.Clients) != 1 || got.Clients[0].Platform != "iphone" || res.Header().Get("Cache-Control") != "no-store" {
				t.Fatalf("无法读取本机客户端列表: %+v, %v", got, err)
			}
			for _, secret := range []string{testClientInstance, testLegacyClient, testToken, localDiagnosticTestToken, "192.0.2.1"} {
				if strings.Contains(res.Body.String(), secret) {
					t.Fatal("在线客户端响应包含私有标识")
				}
			}
		})
	}
}

func TestConnectedClientsAcrossGatewayAndHarness(t *testing.T) {
	upstream, _, _ := fakeAppServerUpstream(t, nil)
	handler, r := appServerGatewayRouterFixtureWithRouter(t, upstream, func(cfg *config.Config) {
		cfg.DeepSeek.Enabled = true
	})
	t.Cleanup(r.Shutdown)
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)

	dial := func(path string) *websocket.Conn {
		t.Helper()
		header := clientPresenceRequest("mac", testClientInstance, "").Header
		conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(server.URL, "http")+path, header)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = conn.Close() })
		return conn
	}
	codex := dial("/api/app-server/ws?session=test-codex")
	harness := dial("/api/harness/ws")
	waitForClientRuntimes(t, r, "codex", "deepseek")
	_ = codex.Close()
	waitForClientRuntimes(t, r, "deepseek")
	_ = harness.Close()
	waitForClientRuntimes(t, r)
}

func TestConnectedClientsExcludeDetachedBrokerAndCountReattachment(t *testing.T) {
	up := newBrokerUpstream(t)
	server, r := brokerTestServer(t, up.url, true)
	t.Cleanup(r.Shutdown)
	session := testLegacyClient + "-codex"
	first := brokerDial(t, server, session)
	upstream := up.accept(t)
	up.emit(t, upstream, brokerTurnStartedFrame)
	readFrameWithMethod(t, first, "turn/started", 3*time.Second)
	waitForClientRuntimes(t, r, "codex")
	_ = first.Close()
	waitForClientRuntimes(t, r)
	waitForBroker(t, r, session, true)
	second := brokerDial(t, server, session)
	waitForClientRuntimes(t, r, "codex")
	if up.connections.Load() != 1 {
		t.Fatal("重连必须走既有 broker")
	}
	_ = second.Close()
	waitForClientRuntimes(t, r)
}

func waitForClientRuntimes(t *testing.T, r *Router, want ...string) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for {
		current := r.clients.snapshot()
		if current.UnidentifiedConnections == 0 {
			if len(want) == 0 && len(current.Clients) == 0 {
				return
			}
			if len(current.Clients) == 1 && slices.Equal(current.Clients[0].Runtimes, want) {
				return
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("在线客户端未更新，期望通道 %v，实际 %+v", want, current)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func TestConnectedClientsHideLegacyNamesFromGatewayLog(t *testing.T) {
	for _, suffix := range []string{"-codex", "-claude", "-agy-probe"} {
		name := strings.Repeat("1", 32) + suffix
		if got := sanitizeGatewayDiagnostic(name); got != "<redacted client>" {
			t.Fatal("client session name visible in log")
		}
	}
}
