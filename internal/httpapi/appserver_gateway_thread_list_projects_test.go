package httpapi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/doctor"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

func TestThreadListProjectSnapshotAcrossDirectories(t *testing.T) {
	root := t.TempDir()
	nested := makeThreadListProjectDirectory(t, root, "parent", "nested")
	left := makeThreadListProjectDirectory(t, nested, "left")
	right := makeThreadListProjectDirectory(t, nested, "right")
	outside := makeThreadListProjectDirectory(t, root, "outside")
	configs := []config.ProjectConfig{
		{ID: "parent", Path: filepath.Dir(nested)},
		{ID: "nested", Name: "First nested", Path: nested},
		{ID: "duplicate", Name: "Second nested", Path: nested},
	}

	for _, mode := range []string{"global", "scoped"} {
		t.Run(mode, func(t *testing.T) {
			router := newThreadListProjectRouter(t, configs)
			var scope string
			if mode == "scoped" {
				scope = nested
			}
			request, response := threadListProjectFrames(t, scope, []string{left, right, outside})
			output := runThreadListProjectPage(t, router, request, response)
			var page struct {
				Result struct {
					Data []struct {
						ID         string `json:"id"`
						MimiRemote struct {
							ProjectID string `json:"projectId"`
						} `json:"mimiRemote"`
					} `json:"data"`
				} `json:"result"`
			}
			if err := json.Unmarshal(output, &page); err != nil {
				t.Fatal(err)
			}
			if len(page.Result.Data) != 2 {
				t.Fatalf("expected two registered directories, got %s", output)
			}
			for i, row := range page.Result.Data {
				wantID := fmt.Sprintf("thread-%d", i)
				if row.ID != wantID {
					t.Fatalf("got thread %q, want %q", row.ID, wantID)
				}
				if mode == "global" && row.MimiRemote.ProjectID != "nested" {
					t.Fatalf("got project %q, want the first nested project", row.MimiRemote.ProjectID)
				}
				if thread, ok := router.gatewayThread("codex", row.ID); !ok || thread.scopeID != "nested" {
					t.Fatalf("thread %q did not retain its nested scope: %+v, present %v", row.ID, thread, ok)
				}
			}
		})
	}
}

func BenchmarkThreadListProjectSnapshot(b *testing.B) {
	configs, distinct := benchmarkThreadListProjectDirectories(b)
	activeProject := configs[0].Path
	repeated := make([]string, len(distinct))
	for i := range repeated {
		repeated[i] = activeProject
	}
	for _, mode := range []string{"global", "scoped"} {
		for _, shape := range []struct {
			name string
			cwds []string
		}{
			{name: "one-directory", cwds: repeated},
			{name: "distinct-directories", cwds: distinct},
		} {
			b.Run(mode+"/"+shape.name, func(b *testing.B) {
				router := newThreadListProjectRouter(b, configs)
				var scope string
				if mode == "scoped" {
					scope = activeProject
				}
				request, response := threadListProjectFrames(b, scope, shape.cwds)
				b.ReportAllocs()
				for b.Loop() {
					runThreadListProjectPage(b, router, request, response)
				}
			})
		}
	}
}

func BenchmarkThreadListProjectSnapshotWebSocket(b *testing.B) {
	configs, cwds := benchmarkThreadListProjectDirectories(b)
	for _, mode := range []string{"global", "scoped"} {
		b.Run(mode, func(b *testing.B) {
			var scope string
			if mode == "scoped" {
				scope = configs[0].Path
			}
			request, response := threadListProjectFrames(b, scope, cwds)
			serverURL, upstreamReady := threadListProjectWebSocket(b, configs, response)
			headers := http.Header{"Authorization": []string{"Bearer " + testToken}}
			lastID := []byte(fmt.Sprintf(`"id":"thread-%d"`, len(cwds)-1))
			for b.Loop() {
				b.StopTimer()
				// A fresh connection exercises a first page without reusing its
				// per-connection history budget. Exclude both local handshakes.
				client, _, err := websocket.DefaultDialer.Dial(serverURL, headers)
				if err != nil {
					b.Fatal(err)
				}
				select {
				case <-upstreamReady:
				case <-time.After(5 * time.Second):
					client.Close()
					b.Fatal("synthetic upstream did not connect")
				}
				if err := client.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
					client.Close()
					b.Fatal(err)
				}
				b.StartTimer()
				if err := client.WriteMessage(websocket.TextMessage, request); err != nil {
					client.Close()
					b.Fatal(err)
				}
				_, output, err := client.ReadMessage()
				b.StopTimer()
				client.Close()
				if err != nil || !bytes.Contains(output, lastID) {
					b.Fatalf("expected the complete page, got %s, err=%v", output, err)
				}
				b.StartTimer()
			}
		})
	}
}

func benchmarkThreadListProjectDirectories(b *testing.B) ([]config.ProjectConfig, []string) {
	b.Helper()
	root := b.TempDir()
	configs := make([]config.ProjectConfig, 400)
	for i := range configs {
		id := fmt.Sprintf("project-%03d", i)
		configs[i] = config.ProjectConfig{ID: id, Path: makeThreadListProjectDirectory(b, root, id)}
	}
	distinct := make([]string, 50)
	for i := range distinct {
		distinct[i] = makeThreadListProjectDirectory(b, configs[0].Path, fmt.Sprintf("work-%02d", i))
	}
	return configs, distinct
}

func threadListProjectWebSocket(t testing.TB, configs []config.ProjectConfig, response []byte) (string, <-chan struct{}) {
	t.Helper()
	ready := make(chan struct{}, 1)
	upgrader := websocket.Upgrader{}
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		connection, err := upgrader.Upgrade(w, request, nil)
		if err != nil {
			return
		}
		defer connection.Close()
		select {
		case ready <- struct{}{}:
		case <-request.Context().Done():
			return
		}
		for {
			if _, _, err := connection.ReadMessage(); err != nil {
				return
			}
			if err := connection.WriteMessage(websocket.TextMessage, response); err != nil {
				return
			}
		}
	}))
	t.Cleanup(upstream.Close)
	upstreamURL := wsURL(upstream.URL, "/")
	registry, err := projects.NewRegistry(configs)
	if err != nil {
		t.Fatal(err)
	}
	cfg := config.Config{
		Auth:      config.AuthConfig{Token: testToken},
		Codex:     config.CodexConfig{Bin: "/bin/cat"},
		Projects:  configs,
		AppServer: config.AppServerConfig{Transport: "ssh", SSHTarget: upstreamURL},
	}
	handler, router := NewRouterWithInstallationIDAndOptions(cfg, registry, doctor.NewChecker("test", cfg, registry), "test", "", RouterOptions{
		AppServerSSH: directWSTestTransport{upstreamURL: upstreamURL},
	})
	t.Cleanup(router.Shutdown)
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	return wsURL(server.URL, appServerGatewayPath), ready
}

func makeThreadListProjectDirectory(t testing.TB, parts ...string) string {
	t.Helper()
	dir := filepath.Join(parts...)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	real, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	return real
}

func newThreadListProjectRouter(t testing.TB, configs []config.ProjectConfig) *Router {
	t.Helper()
	registry, err := projects.NewRegistry(configs)
	if err != nil {
		t.Fatal(err)
	}
	return &Router{projects: registry, gatewayThreads: map[string]appServerGatewayAllowedThread{}}
}

func threadListProjectFrames(t testing.TB, scope string, cwds []string) (request, response []byte) {
	t.Helper()
	params := map[string]any{"limit": len(cwds)}
	if scope != "" {
		params["cwd"] = scope
	}
	request, err := json.Marshal(map[string]any{"id": 1, "method": "thread/list", "params": params})
	if err != nil {
		t.Fatal(err)
	}
	rows := make([]map[string]string, len(cwds))
	for i, cwd := range cwds {
		rows[i] = map[string]string{"id": fmt.Sprintf("thread-%d", i), "cwd": cwd}
	}
	response, err = json.Marshal(map[string]any{
		"id":     1,
		"result": map[string]any{"data": rows, "nextCursor": nil},
	})
	if err != nil {
		t.Fatal(err)
	}
	return request, response
}

func runThreadListProjectPage(t testing.TB, router *Router, request, response []byte) []byte {
	t.Helper()
	policy := newAppServerGatewayPolicy(router, "codex")
	defer policy.close()
	if _, err := policy.validateClientFrame(websocket.TextMessage, request); err != nil {
		t.Fatal(err)
	}
	output, forward, err := policy.observeUpstreamFrame(websocket.TextMessage, response)
	if err != nil || !forward {
		t.Fatalf("thread/list page failed: forward=%v err=%+v", forward, err)
	}
	return output
}
