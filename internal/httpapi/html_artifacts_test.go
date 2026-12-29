package httpapi

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/protocolcontract"
	"github.com/gorilla/websocket"
)

type htmlFixture struct {
	testServer
	policy  *appServerGatewayPolicy
	conn    *websocket.Conn
	unbind  func()
	home    string
	path    string
	binding string
}

func newHTMLFixture(t *testing.T) htmlFixture {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("the extra local visualization scope requires no-follow file handles")
	}
	home := t.TempDir()
	s := newTestServerWithConfig(t, func(cfg *config.Config) {
		cfg.AppServer.Transport = "local"
		cfg.Codex.Env["CODEX_HOME"] = home
	})
	path := filepath.Join(home, "visualizations", "2026", "12", "16", "thread-one", "timer.html")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("<p>v1</p>"), 0600); err != nil {
		t.Fatal(err)
	}
	root, err := filepath.EvalSymlinks(s.router.cfg.Projects[0].Path)
	if err != nil {
		t.Fatal(err)
	}
	p := newAppServerGatewayPolicy(s.router, appServerRuntimeCodexID)
	t.Cleanup(p.close)
	p.allowThread(appServerGatewayAllowedThread{id: "thread-one", cwd: root, scopeID: "demo", runtimeID: appServerRuntimeCodexID})
	conn := &websocket.Conn{}
	req := authedRequest(t, "GET", "/api/app-server/ws", nil)
	binding := strings.Repeat("ab", 32)
	req.Header.Set(htmlBindingHeader, binding)
	unbind := s.router.bindHTMLClient(conn, req)
	t.Cleanup(unbind)
	return htmlFixture{s, p, conn, unbind, home, path, binding}
}

func htmlMarker(path string) string {
	raw, _ := json.Marshal(map[string]string{"path": path})
	return visualizePrefix + string(raw) + visualizeSuffix
}

func htmlTestItem(path string) map[string]any {
	return map[string]any{"id": "answer", "type": "agentMessage", "phase": "final_answer",
		"text": "Try this\n" + htmlMarker(path) + "\nThen report back."}
}

func htmlTestNotification(path string) []byte {
	payload, _ := json.Marshal(map[string]any{
		"method": "item/completed",
		"params": map[string]any{"threadId": "thread-one", "turnId": "turn", "item": htmlTestItem(path)},
	})
	return payload
}

func (f htmlFixture) project(t *testing.T, payload []byte) ([]htmlBlock, func(bool)) {
	t.Helper()
	decision := f.policy.observeUpstreamFrameDecision(websocket.TextMessage, payload)
	if decision.releasePins != nil {
		defer decision.releasePins(0)
	}
	if !decision.forward || decision.policyErr != nil {
		t.Fatal("expected an authorized frame")
	}
	data, finish := f.policy.prepareHTMLDelivery(f.conn, f.policy.activeSinkGen(), decision.forwardPayload, decision.artifactHistory)
	var frame struct {
		Presentation struct {
			Blocks []htmlBlock `json:"blocks"`
		} `json:"mimiPresentation"`
	}
	if json.Unmarshal(data, &frame) != nil {
		t.Fatal("invalid projected frame")
	}
	blocks := frame.Presentation.Blocks
	if len(blocks) != 0 {
		if bytes.Contains(data, []byte(f.home)) || !bytes.Contains(data, []byte("mimi-visualization")) || finish == nil {
			t.Fatal("expected safe block without a source path")
		}
	}
	return blocks, finish
}

func (f htmlFixture) live(t *testing.T) htmlBlock {
	t.Helper()
	blocks, done := f.project(t, htmlTestNotification(f.path))
	if len(blocks) != 1 {
		t.Fatal("expected a live preview")
	}
	done(true)
	return blocks[0]
}

func (f htmlFixture) request(t *testing.T, body any, change func(*http.Request)) *httptest.ResponseRecorder {
	t.Helper()
	req := authedRequest(t, "POST", "/api/artifacts/read", body)
	req.Header.Set(htmlBindingHeader, f.binding)
	req.Header.Set(protocolcontract.ClientRevisionHeader, "2")
	req.Header.Set(protocolcontract.MinimumServerRevisionHeader, "1")
	if change != nil {
		change(req)
	}
	rec := httptest.NewRecorder()
	f.handler.ServeHTTP(rec, req)
	return rec
}

func (f htmlFixture) read(t *testing.T, id string, status int) *httptest.ResponseRecorder {
	t.Helper()
	rec := f.request(t, map[string]string{"artifactId": id}, nil)
	if rec.Code != status || rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("read returned status %d (want %d), no-store=%t", rec.Code, status, rec.Header().Get("Cache-Control") == "no-store")
	}
	if status != 200 && rec.Body.Len() != 0 {
		t.Error("failed read disclosed content")
	}
	return rec
}

func TestHTMLArtifactSizeBoundaries(t *testing.T) {
	f := newHTMLFixture(t)
	id := f.live(t).ArtifactID
	const oldLimit = 1 << 20
	const limit = 2 << 20
	for _, size := range []int{oldLimit - 1, oldLimit, oldLimit + 1, 1_336_509, limit, limit + 1} {
		t.Run(strconv.Itoa(size), func(t *testing.T) {
			const end = "<button>完成</button>"
			body := append(bytes.Repeat([]byte(" "), size-len(end)), end...)
			if err := os.WriteFile(f.path, body, 0600); err != nil {
				t.Fatal(err)
			}
			if size > limit {
				rec := f.read(t, id, http.StatusRequestEntityTooLarge)
				if rec.Header().Get("X-Mimi-Artifact-Max-Bytes") != strconv.Itoa(limit) {
					t.Fatal("size rejection must report the current HTML limit")
				}
				return
			}
			rec := f.read(t, id, http.StatusOK)
			digest := sha256.Sum256(body)
			if !bytes.Equal(rec.Body.Bytes(), body) || rec.Header().Get("X-Mimi-Content-Version") != hex.EncodeToString(digest[:]) {
				t.Fatal("preview or version mismatch")
			}
		})
	}
}

func TestHTMLArtifactReadRequiresStrictAuthenticationAndCurrentSocket(t *testing.T) {
	f := newHTMLFixture(t)
	block := f.live(t)
	if block.ThreadID != "thread-one" || block.ItemID != "answer" || block.TurnID != "turn" ||
		block.Kind != "html" || block.Anchor != 0 || len(block.BlockID) != 32 || len(block.ArtifactID) != 32 {
		t.Fatal("wrong block identity")
	}
	body := map[string]string{"artifactId": block.ArtifactID}
	for _, test := range []struct {
		name string
		edit func(*http.Request)
		want int
	}{
		{"unauthenticated", func(r *http.Request) { r.Header.Del("Authorization") }, 401},
		{"no binding", func(r *http.Request) { r.Header.Del(htmlBindingHeader) }, 404},
		{"other socket", func(r *http.Request) { r.Header.Set(htmlBindingHeader, strings.Repeat("ef", 32)) }, 404},
		{"duplicate binding", func(r *http.Request) { r.Header.Add(htmlBindingHeader, f.binding) }, 404},
		{"query", func(r *http.Request) { r.URL.RawQuery = "path=x" }, 400},
		{"method", func(r *http.Request) { r.Method = "GET" }, 405},
	} {
		t.Run(test.name, func(t *testing.T) {
			if got := f.request(t, body, test.edit).Code; got != test.want {
				t.Fatalf("got %d, want %d", got, test.want)
			}
		})
	}
	if f.request(t, map[string]string{"artifactId": block.ArtifactID, "path": f.path}, nil).Code != 400 {
		t.Error("accepted caller-selected path")
	}
	f.read(t, block.BlockID, 404)
	rec := f.read(t, block.ArtifactID, 200)
	expected := sha256.Sum256([]byte("<p>v1</p>"))
	version := rec.Header().Get("X-Mimi-Content-Version")
	if rec.Body.String() != "<p>v1</p>" || rec.Header().Get("Content-Type") != "application/octet-stream" ||
		version != hex.EncodeToString(expected[:]) {
		t.Fatal("missing body or incorrect version")
	}
	body["knownContentVersion"] = version
	if unchanged := f.request(t, body, nil); unchanged.Code != 204 || unchanged.Body.Len() != 0 {
		t.Error("expected empty unchanged response")
	}
	if err := os.WriteFile(f.path, []byte("<p>v2</p>"), 0600); err != nil {
		t.Fatal(err)
	}
	if changed := f.request(t, body, nil); changed.Code != 200 || changed.Body.String() != "<p>v2</p>" ||
		changed.Header().Get("X-Mimi-Content-Version") == version {
		t.Error("file replacement must not restore the previous content version")
	}
	f.unbind()
	f.read(t, block.ArtifactID, 404)
}

func TestHTMLArtifactGrantFollowsDeliveryAndLifetime(t *testing.T) {
	f := newHTMLFixture(t)
	blocks, done := f.project(t, htmlTestNotification(f.path))
	if len(blocks) != 1 {
		t.Fatal("missing pending grant")
	}
	id := blocks[0].ArtifactID
	binding, _ := hex.DecodeString(f.binding)
	started := make(chan struct{})
	result := make(chan bool)
	go func() {
		close(started)
		_, release, status := f.router.artifacts.acquire(context.Background(), sha256.Sum256(binding), id)
		ok := status == http.StatusOK
		if ok {
			release()
		}
		result <- ok
	}()
	<-started
	deadline := time.Now().Add(time.Second)
	for {
		f.router.artifacts.mu.Lock()
		reading := f.router.artifacts.clients[f.conn].reading
		f.router.artifacts.mu.Unlock()
		if reading || time.Now().After(deadline) {
			break
		}
		runtime.Gosched()
	}
	f.read(t, id, http.StatusTooManyRequests) // Only one pending read per connection.
	done(false)
	if <-result {
		t.Fatal("failed write produced a usable grant")
	}
	f.read(t, id, 404)
	next := f.live(t)
	f.router.artifacts.mu.Lock()
	f.router.artifacts.clients[f.conn].grants[next.ArtifactID].expires = time.Now().Add(-time.Minute)
	f.router.artifacts.mu.Unlock()
	f.read(t, next.ArtifactID, 404)
	next = f.live(t)
	f.policy.currentSinkGen = func() uint64 { return 2 }
	f.read(t, next.ArtifactID, 404)
	next = f.live(t)
	f.policy.close()
	f.read(t, next.ArtifactID, 404)
}

func TestHTMLArtifactBusyDoesNotInvalidateGrants(t *testing.T) {
	f := newHTMLFixture(t)
	id := f.live(t).ArtifactID
	registry := &f.router.artifacts
	setReads := func(n int) {
		registry.mu.Lock()
		defer registry.mu.Unlock()
		registry.reads = n
	}
	setReads(htmlMaxConcurrentReads)
	if rec := f.read(t, id, http.StatusTooManyRequests); rec.Header().Get("Retry-After") != "1" {
		t.Fatal("missing bounded retry hint")
	}
	f.read(t, strings.Repeat("0", 32), http.StatusNotFound)
	setReads(0)
	f.read(t, id, http.StatusOK)
	setReads(htmlMaxConcurrentReads)
	f.policy.currentSinkGen = func() uint64 { return 2 }
	f.read(t, id, http.StatusNotFound)
}

func TestHTMLArtifactFallbackKeepsOnlyReadableMarkers(t *testing.T) {
	for _, mode := range []string{"oversize", "no reservations", "history cap"} {
		t.Run(mode, func(t *testing.T) {
			f := newHTMLFixture(t)
			history := &appServerGatewayPendingHistoryRequest{
				method: "thread/items/list", threadID: "thread-one", filterFingerprint: "turn",
				artifactSinkGen: f.policy.activeSinkGen(),
			}
			item := htmlTestItem(f.path)
			frame := map[string]any{
				"id": 72, "mimiPresentation": "untrusted",
				"result": map[string]any{"data": []any{map[string]any{"turnId": "turn", "item": item}}},
			}
			payload, _ := json.Marshal(frame)
			if mode == "no reservations" {
				// Pending deliveries cannot be evicted.
				client := f.router.artifacts.clients[f.conn]
				for range htmlMaxGrantsPerClient {
					g := &htmlGrant{expires: time.Now().Add(time.Minute), delivered: make(chan struct{})}
					client.grants[strings.Repeat("x", len(client.grants)+1)] = g
				}
			} else {
				padding := bytes.Repeat([]byte("p"), appServerGatewayHistoryResponseCapBytes-len(payload))
				if mode == "history cap" {
					// JSON encoding expands a literal Unicode line separator.
					copy(padding, strings.Repeat("\u2028", 200))
				}
				payload = bytes.Replace(payload, []byte("Try this"), append(padding, "Try this"...), 1)
			}
			data, finish := f.policy.prepareHTMLDelivery(f.conn, history.artifactSinkGen, payload, history)
			if finish != nil || len(data) > appServerGatewayHistoryResponseCapBytes || !json.Valid(data) ||
				bytes.Contains(data, []byte(f.path)) || bytes.Contains(data, []byte("visualize")) ||
				bytes.Contains(data, []byte("mimiPresentation")) || bytes.Contains(data, []byte("mimi-visualization")) {
				t.Fatal("returned original directive, unbacked card or oversized response")
			}
			if !bytes.Contains(data, []byte(`"id":72`)) {
				t.Fatal("lost request ID")
			}
			if mode == "history cap" {
				if !bytes.Contains(data, []byte("history_response_too_large")) {
					t.Fatal("expected a bounded history error")
				}
			} else if !bytes.Contains(data, []byte("[HTML]")) || !bytes.Contains(data, []byte("Then report back.")) {
				t.Fatal("lost placeholder or surrounding text")
			}
		})
	}
}

func TestHTMLArtifactOnlyAllowsLocalOwnedRegularFiles(t *testing.T) {
	for _, kind := range []string{"symlink", "hard link", "missing", "directory", "ancestor link", "oversize"} {
		t.Run(kind, func(t *testing.T) {
			f := newHTMLFixture(t)
			id := f.live(t).ArtifactID
			other := filepath.Join(f.home, "other")
			must := func(err error) {
				if err != nil {
					t.Fatal(err)
				}
			}
			switch kind {
			case "symlink":
				must(os.Rename(f.path, other))
				must(os.Symlink(other, f.path))
			case "hard link":
				must(os.Link(f.path, other))
			case "missing":
				must(os.Rename(f.path, other))
			case "directory":
				must(os.Rename(f.path, other))
				must(os.Mkdir(f.path, 0700))
			case "ancestor link":
				must(os.Rename(filepath.Dir(f.path), other))
				must(os.Symlink(other, filepath.Dir(f.path)))
			case "oversize":
				must(os.Truncate(f.path, htmlMaxSize+1))
				f.read(t, id, 413)
				return
			}
			f.read(t, id, 404)
		})
	}
}

func TestHTMLArtifactHistoryMatchesLiveAndReissuesReference(t *testing.T) {
	for _, method := range []string{"thread/items/list", "thread/turns/list", "thread/read", "thread/resume"} {
		t.Run(method, func(t *testing.T) {
			f := newHTMLFixture(t)
			live := f.live(t)
			params := map[string]any{"threadId": "thread-one"}
			turn := map[string]any{"id": "turn", "status": "completed", "items": []any{htmlTestItem(f.path)}}
			result := map[string]any{"nextCursor": nil}
			switch method {
			case "thread/items/list":
				params["turnId"] = "turn"
				result["data"] = []any{map[string]any{"turnId": "turn", "item": htmlTestItem(f.path)}}
			case "thread/turns/list":
				params["itemsView"] = "full"
				result["data"] = []any{turn}
			default:
				if method == "thread/read" {
					params["includeTurns"] = true
				} else {
					params["cwd"] = f.router.cfg.Projects[0].Path
					params["initialTurnsPage"] = map[string]any{"limit": 5, "itemsView": "summary"}
				}
				result["thread"] = map[string]any{"id": "thread-one", "cwd": f.router.cfg.Projects[0].Path, "turns": []any{turn}}
			}
			request, _ := json.Marshal(map[string]any{"id": 7, "method": method, "params": params})
			if _, err := f.policy.validateClientFrame(websocket.TextMessage, request); err != nil {
				t.Fatalf("history request rejected: %s", err.message)
			}
			payload, _ := json.Marshal(map[string]any{"id": 7, "result": result})
			blocks, done := f.project(t, payload)
			if len(blocks) != 1 || blocks[0].BlockID != live.BlockID || blocks[0].ArtifactID == live.ArtifactID {
				t.Fatal("missing stable block or fresh reference on history")
			}
			done(true)
			f.read(t, blocks[0].ArtifactID, 200)
		})
	}
}

func TestHTMLArtifactProjectionIgnoresExamplesAndForeignFiles(t *testing.T) {
	f := newHTMLFixture(t)
	for _, path := range []string{
		strings.Replace(f.path, "thread-one", "thread-two", 1),
		strings.Replace(f.path, "/12/", "/15/", 1),
		filepath.Join(f.home, "timer.html"),
		filepath.Dir(f.path) + "/../thread-one/timer.html",
		f.path + ".js", "file://" + f.path, "timer.html",
	} {
		if blocks, done := f.project(t, htmlTestNotification(path)); len(blocks) != 0 || done != nil {
			t.Fatal("accepted a foreign path")
		}
	}
	marker := htmlMarker(f.path)
	lines := []string{"before " + marker, "    " + marker, "> " + marker, "~~~html", marker, "~~~",
		"inline " + marker + " after", marker[:len(marker)-3]}
	if got := rewriteHTMLMarkers(strings.Join(lines, "\n"), func(string, int) string {
		t.Fatal("example activated")
		return ""
	}); got != strings.Join(lines, "\n") {
		t.Error("changed literal content")
	}
	frame := htmlTestNotification(f.path)
	if data, done := f.policy.prepareHTMLDelivery(&websocket.Conn{}, 0, frame, nil); !bytes.Equal(data, frame) || done != nil {
		t.Fatal("changed the payload for a legacy client")
	}
	if _, done := f.policy.prepareHTMLDelivery(f.conn, 7, frame, nil); done != nil {
		t.Fatal("stale sink acquired a grant")
	}
	if _, done := f.policy.prepareHTMLDelivery(f.conn, 0, bytes.Replace(frame, []byte("agentMessage"), []byte("userMessage"), 1), nil); done != nil {
		t.Fatal("unexpected grant to user content")
	}
}

func TestHTMLArtifactDoesNotAuthorizeOrdinaryTemporaryFiles(t *testing.T) {
	marker := htmlMarker("/tmp/visualizations/2026/01/01/thread/timer.html")
	for _, raw := range []string{marker, "before " + marker + " after", marker + marker, strings.TrimSuffix(marker, visualizeSuffix)} {
		text := raw + "\n[Notes](/tmp/notes.txt)"
		var paths []string
		collectAgentItemFilePaths("agentMessage", map[string]any{"text": text}, func(path string) {
			paths = append(paths, path)
		})
		if len(paths) != 1 || paths[0] != "/tmp/notes.txt" {
			t.Fatal("visualization affected ordinary file grants")
		}
	}
}

func TestHTMLArtifactSSHDoesNotUseLocalCodexHome(t *testing.T) {
	s := newTestServerWithConfig(t, func(cfg *config.Config) {
		cfg.AppServer.Transport = "ssh"
		cfg.Codex.Env["CODEX_HOME"] = t.TempDir()
	})
	if s.router.capabilities.enabled(htmlArtifactCapability) {
		t.Error("advertised local artifact access through SSH")
	}
}

func TestHTMLArtifactEndToEndWebSocketDelivery(t *testing.T) {
	for _, broker := range []bool{false, true} {
		name := "direct"
		if broker {
			name = "broker"
		}
		t.Run(name, func(t *testing.T) {
			f := newHTMLFixture(t)
			f.unbind()
			upstreamURL, _, _ := fakeAppServerUpstream(t, func(upstream *websocket.Conn, kind int, payload []byte) {
				var request struct {
					Method string `json:"method"`
					ID     any    `json:"id"`
				}
				if json.Unmarshal(payload, &request) != nil {
					return
				}
				switch request.Method {
				case "initialize":
					_ = upstream.WriteJSON(map[string]any{"id": request.ID, "result": map[string]any{"userAgent": "fixture"}})
				case "initialized":
					_ = upstream.WriteMessage(kind, htmlTestNotification(f.path))
				case "thread/items/list":
					_ = upstream.WriteJSON(map[string]any{"id": request.ID, "result": map[string]any{
						"data": []any{map[string]any{"turnId": "turn", "item": htmlTestItem(f.path)}}, "nextCursor": nil,
					}})
				}
			})
			f.router.appServerSSH = directWSTestTransport{upstreamURL: upstreamURL}
			f.router.cfg.AppServer.ApprovalBroker = &broker
			srv := httptest.NewServer(f.handler)
			defer srv.Close()
			defer f.router.shutdownCodexGateways()
			connect := func(binding string) *websocket.Conn {
				head := authedRequest(t, "GET", appServerGatewayPath, nil).Header
				head.Set(htmlBindingHeader, binding)
				conn, _, err := websocket.DefaultDialer.Dial(wsURL(srv.URL, appServerGatewayPath)+"?session=html-preview", head)
				if err != nil {
					t.Fatal("could not establish fixture socket")
				}
				_ = conn.SetReadDeadline(time.Now().Add(4 * time.Second))
				if conn.WriteJSON(map[string]any{"id": 1, "method": "initialize", "params": map[string]any{
					"clientInfo": map[string]any{"name": "mimi_remote", "version": "0.1.0"},
				}}) != nil {
					t.Fatal("handshake write failed")
				}
				var response map[string]any
				if err := conn.ReadJSON(&response); err != nil || response["result"] == nil {
					t.Fatal("handshake failed")
				}
				if err := conn.WriteJSON(map[string]any{"method": "initialized", "params": map[string]any{}}); err != nil {
					t.Fatal("initialized write failed")
				}
				return conn
			}
			read := func(conn *websocket.Conn) htmlBlock {
				var frame struct {
					Presentation struct {
						Blocks []htmlBlock `json:"blocks"`
					} `json:"mimiPresentation"`
				}
				if err := conn.ReadJSON(&frame); err != nil || len(frame.Presentation.Blocks) != 1 {
					t.Fatalf("expected one delivered block (error %v)", err)
				}
				return frame.Presentation.Blocks[0]
			}
			conn := connect(f.binding)
			live := read(conn)
			f.read(t, live.ArtifactID, 200)
			if broker {
				_ = conn.Close()
				other := strings.Repeat("ac", 32)
				conn = connect(other)
				f.read(t, live.ArtifactID, 404)
				f.binding = other
				f.read(t, live.ArtifactID, 404)
			}
			defer conn.Close()
			if err := conn.WriteJSON(map[string]any{"id": 2, "method": "thread/items/list", "params": map[string]any{
				"threadId": "thread-one", "turnId": "turn", "limit": 250, "sortDirection": "desc",
			}}); err != nil {
				t.Fatal("history request failed")
			}
			history := read(conn)
			if history.BlockID != live.BlockID || history.ArtifactID == live.ArtifactID {
				t.Fatal("invalid history reference")
			}
			f.read(t, history.ArtifactID, 200)
		})
	}
}
