package httpapi

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"log"
	"math/rand"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

const (
	benchGatewayThreadID         = "thread-bench-001"
	benchGatewayScopeID          = "project-bench-001"
	benchClaudeHistoryRequestID  = 42
	benchWSReadTimeout           = 5 * time.Second
	benchConfigProbeDelaySeconds = "0.025"
	benchConfigWarmupCalls       = 4
	benchConfigWarmSamples       = 64
	benchConfigColdSamples       = 20
	benchConfigStaleC1Samples    = 20
	benchConfigStaleC4Batches    = 8 // 8 批 × 4 并发 = 32 个逐请求样本
)

type benchWSPair struct {
	server *websocket.Conn
	client *websocket.Conn
}

func newBenchWSPair(b *testing.B) *benchWSPair {
	b.Helper()
	upgrader := websocket.Upgrader{
		CheckOrigin: func(*http.Request) bool { return true },
	}
	serverConnCh := make(chan *websocket.Conn, 1)
	errCh := make(chan error, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			errCh <- err
			return
		}
		serverConnCh <- conn
	}))

	clientConn, _, err := websocket.DefaultDialer.Dial(wsURL(srv.URL, "/"), nil)
	if err != nil {
		srv.Close()
		b.Fatalf("dial bench websocket failed: %v", err)
	}
	var serverConn *websocket.Conn
	select {
	case serverConn = <-serverConnCh:
	case err := <-errCh:
		_ = clientConn.Close()
		srv.Close()
		b.Fatalf("upgrade bench websocket failed: %v", err)
	case <-time.After(5 * time.Second):
		_ = clientConn.Close()
		srv.Close()
		b.Fatal("timed out waiting for bench websocket upgrade")
	}

	b.Cleanup(func() {
		_ = serverConn.Close()
		_ = clientConn.Close()
		srv.Close()
	})
	return &benchWSPair{server: serverConn, client: clientConn}
}

type benchWSFrameResult struct {
	data []byte
	err  error
}

type benchWSDrain struct {
	conn     *websocket.Conn
	received atomic.Int64
	closing  atomic.Bool
	failed   atomic.Bool
	done     chan struct{}
	errMu    sync.Mutex
	readErr  error
	stopOnce sync.Once
}

func readBenchWSMessage(conn *websocket.Conn, timeout time.Duration) (int, []byte, error) {
	if err := conn.SetReadDeadline(time.Now().Add(timeout)); err != nil {
		return 0, nil, err
	}
	return conn.ReadMessage()
}

func startBenchWSReadOne(conn *websocket.Conn, timeout time.Duration) <-chan benchWSFrameResult {
	ch := make(chan benchWSFrameResult, 1)
	go func() {
		_, data, err := readBenchWSMessage(conn, timeout)
		ch <- benchWSFrameResult{data: data, err: err}
	}()
	return ch
}

func startBenchWSDrain(b *testing.B, conn *websocket.Conn) *benchWSDrain {
	b.Helper()
	d := &benchWSDrain{
		conn: conn,
		done: make(chan struct{}),
	}
	go func() {
		defer close(d.done)
		for {
			if _, _, err := readBenchWSMessage(conn, benchWSReadTimeout); err != nil {
				if !d.closing.Load() {
					d.errMu.Lock()
					d.readErr = err
					d.errMu.Unlock()
					d.failed.Store(true)
				}
				return
			}
			d.received.Add(1)
		}
	}()
	b.Cleanup(d.stop)
	return d
}

func (d *benchWSDrain) stop() {
	d.stopOnce.Do(func() {
		d.closing.Store(true)
		_ = d.conn.Close()
		<-d.done
	})
}

func (d *benchWSDrain) err() error {
	d.errMu.Lock()
	defer d.errMu.Unlock()
	return d.readErr
}

func (d *benchWSDrain) waitAndVerify(b *testing.B, want int64) {
	b.Helper()
	deadline := time.Now().Add(benchWSReadTimeout)
	for {
		got := d.received.Load()
		if err := d.err(); err != nil {
			b.Fatalf("websocket drain read failed: err=%v received=%d want=%d", err, got, want)
		}
		if got >= want {
			break
		}
		select {
		case <-d.done:
			b.Fatalf("websocket drain exited early: err=%v received=%d want=%d", d.err(), d.received.Load(), want)
		default:
		}
		if time.Now().After(deadline) {
			b.Fatalf("timed out waiting for forwarded frames: got=%d want=%d", got, want)
		}
		time.Sleep(time.Millisecond)
	}
	if err := d.err(); err != nil {
		b.Fatalf("websocket drain read failed: err=%v received=%d want=%d", err, d.received.Load(), want)
	}
	if got := d.received.Load(); got != want {
		b.Fatalf("unexpected forwarded frame count: got=%d want=%d", got, want)
	}
}

func newBenchGatewayRouterAndPolicy(b *testing.B, runtimeID string) (*Router, *appServerGatewayPolicy, *relayGatewayConnMonitor) {
	b.Helper()
	projectDir := makeThreadListProjectDirectory(b, b.TempDir(), "bench-project")
	registry, err := projects.NewRegistry([]config.ProjectConfig{{ID: benchGatewayScopeID, Path: projectDir}})
	if err != nil {
		b.Fatalf("new project registry: %v", err)
	}
	monitorRoot := newRelayMonitor()
	router := &Router{
		projects:       registry,
		monitor:        monitorRoot,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
	}
	policy := newAppServerGatewayPolicy(router, runtimeID)
	policy.allowThread(appServerGatewayAllowedThread{
		id:                   benchGatewayThreadID,
		runtimeID:            runtimeID,
		cwd:                  projectDir,
		scopeID:              benchGatewayScopeID,
		canAcceptDirectInput: true,
		directInputKnown:     true,
	})
	connMonitor := monitorRoot.startGatewayConnection("127.0.0.1:12345", "127.0.0.1:8787", "ws://bench-upstream", 0)
	b.Cleanup(func() {
		connMonitor.finish("bench_done")
		policy.close()
	})
	return router, policy, connMonitor
}

func makeBenchDeltaNotification(b *testing.B, deltaBytes int, seq uint64) []byte {
	b.Helper()
	params := map[string]any{
		"threadId": benchGatewayThreadID,
		"turnId":   "turn-bench-001",
		"itemId":   "item-bench-001",
		"delta":    strings.Repeat("a", deltaBytes),
	}
	frame := map[string]any{
		"method": "item/agentMessage/delta",
		"params": params,
	}
	if seq > 0 {
		frame[claudeBridgeSeqField] = seq
	}
	raw, err := json.Marshal(frame)
	if err != nil {
		b.Fatalf("marshal delta notification: %v", err)
	}
	return raw
}

func makeBenchCompactJSONPayload(b *testing.B, targetBytes int, multiline bool) []byte {
	b.Helper()
	const chunkLen = 256
	count := max(1, targetBytes/(chunkLen+32))
	items := make([]map[string]any, count)
	text := strings.Repeat("x", chunkLen)
	for i := range items {
		items[i] = map[string]any{
			"id":    fmt.Sprintf("item-%05d", i),
			"index": i,
			"text":  text,
		}
	}
	root := map[string]any{
		"id":     42,
		"method": "turn/start",
		"params": map[string]any{
			"threadId": benchGatewayThreadID,
			"items":    items,
		},
	}
	var (
		raw []byte
		err error
	)
	if multiline {
		raw, err = json.MarshalIndent(root, "", "  ")
	} else {
		raw, err = json.Marshal(root)
	}
	if err != nil {
		b.Fatalf("marshal compact json fixture: %v", err)
	}
	return raw
}

func makeBenchPNGDataURL(b *testing.B, width, height int) string {
	b.Helper()
	rng := rand.New(rand.NewSource(20260410))
	img := image.NewRGBA(image.Rect(0, 0, width, height))
	for y := range height {
		for x := range width {
			img.SetRGBA(x, y, color.RGBA{
				R: uint8(rng.Intn(256)),
				G: uint8(rng.Intn(256)),
				B: uint8(rng.Intn(256)),
				A: 255,
			})
		}
	}
	var pngBuf bytes.Buffer
	if err := png.Encode(&pngBuf, img); err != nil {
		b.Fatalf("encode synthetic png: %v", err)
	}
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(pngBuf.Bytes())
}

func makeBenchHistoryOutputChunk(b *testing.B, idx int, suffix string, wantLen int) string {
	b.Helper()
	// 固定宽度 40 字节首行 + 共享后缀，保证每条工具输出等长（80 KiB）且内容哈希互异。
	header := fmt.Sprintf("RUN  %06d internal/httpapi TestBench \n", idx)
	out := header + suffix
	if len(out) != wantLen {
		b.Fatalf("history output chunk[%d] length=%d want=%d", idx, len(out), wantLen)
	}
	return out
}

func makeBenchHistoryResponse(b *testing.B, targetBytes int) ([]byte, int) {
	b.Helper()
	imgDim := 220
	if targetBytes >= 4<<20 {
		imgDim = 420
	}
	imageDataURL := makeBenchPNGDataURL(b, imgDim, imgDim)
	const lineText = "PASS internal/httpapi TestBench (0.01s)\n" // 40 bytes
	const lineCount = 2048                                       // 80 KiB (> 64 KiB)
	chunkLen := len(lineText) * lineCount
	outputSuffix := strings.Repeat(lineText, lineCount-1)
	items := []map[string]any{
		{
			"id":   "item-img-1",
			"type": "image",
			"url":  imageDataURL,
		},
	}
	approx := len(imageDataURL) + 256
	idx := 0
	for approx < targetBytes || idx == 0 {
		outputChunk := makeBenchHistoryOutputChunk(b, idx, outputSuffix, chunkLen)
		items = append(items, map[string]any{
			"id":               fmt.Sprintf("item-cmd-%03d", idx),
			"type":             "commandExecution",
			"command":          "go test ./...",
			"aggregatedOutput": outputChunk,
		})
		approx += len(outputChunk) + 128
		idx++
	}
	raw, err := json.Marshal(map[string]any{
		"id": 99,
		"result": map[string]any{
			"thread": map[string]any{
				"id": benchGatewayThreadID,
				"turns": []map[string]any{
					{
						"id":    "turn-hist-1",
						"items": items,
					},
				},
			},
		},
	})
	if err != nil {
		b.Fatalf("marshal history response: %v", err)
	}
	return raw, idx
}

func resetAndRegisterBenchHistoryRequest(b *testing.B, router *Router, policy *appServerGatewayPolicy, reqPayload []byte) {
	b.Helper()
	policy.mu.Lock()
	clear(policy.historyBudgets)
	clear(policy.historyContinuations)
	policy.mu.Unlock()
	router.gatewayHistoryBudgetMu.Lock()
	router.gatewayHistoryGlobalBudget = appServerGatewayHistoryBudget{}
	router.gatewayHistoryBudgetMu.Unlock()
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, reqPayload); policyErr != nil {
		b.Fatalf("register history request failed: %s", policyErr.message)
	}
}

func assertBenchPolicyPendingEmpty(b *testing.B, policy *appServerGatewayPolicy) {
	b.Helper()
	policy.mu.Lock()
	defer policy.mu.Unlock()
	if len(policy.pendingHistory) != 0 || len(policy.pendingThreads) != 0 || len(policy.pendingClientRequests) != 0 {
		b.Fatalf(
			"expected pending maps drained after history response: history=%d threads=%d client=%d",
			len(policy.pendingHistory),
			len(policy.pendingThreads),
			len(policy.pendingClientRequests),
		)
	}
}

func encodeBenchClaudeCursor(b *testing.B, id string, pos int, incl bool) string {
	b.Helper()
	raw, err := json.Marshal(struct {
		ID   string `json:"id"`
		Pos  int    `json:"pos"`
		Incl bool   `json:"incl,omitempty"`
	}{ID: id, Pos: pos, Incl: incl})
	if err != nil {
		b.Fatalf("marshal claude cursor: %v", err)
	}
	return base64.RawURLEncoding.EncodeToString(raw)
}

func assertBenchClaudeHistoryResponseEnvelope(b *testing.B, raw []byte, wantID int, wantNextCursor string) {
	b.Helper()
	var topLevel map[string]json.RawMessage
	if err := json.Unmarshal(raw, &topLevel); err != nil {
		b.Fatalf("preflight claude history response invalid json: %v", err)
	}
	var rpcVersion string
	if rawVer, ok := topLevel["jsonrpc"]; !ok || json.Unmarshal(rawVer, &rpcVersion) != nil || rpcVersion != "2.0" {
		b.Fatalf("preflight claude history response invalid jsonrpc=%q", string(rawVer))
	}
	var gotID int
	if rawID, ok := topLevel["id"]; !ok || json.Unmarshal(rawID, &gotID) != nil || gotID != wantID {
		b.Fatalf("preflight claude history response id=%q want=%d", string(rawID), wantID)
	}
	// 仅检查顶层 RPC 信封是否包含 error，避免将回合对象内合法的 "error": null 误判为 RPC 错误。
	if rawErr, hasErr := topLevel["error"]; hasErr {
		b.Fatalf("preflight claude history response unexpected top-level error: %s", string(rawErr))
	}
	rawResult, hasResult := topLevel["result"]
	if !hasResult || len(bytes.TrimSpace(rawResult)) == 0 || bytes.Equal(bytes.TrimSpace(rawResult), []byte("null")) {
		b.Fatalf("preflight claude history response missing top-level result")
	}
	var page struct {
		Data []struct {
			ID        string          `json:"id"`
			ItemsView string          `json:"itemsView"`
			Status    string          `json:"status"`
			Error     json.RawMessage `json:"error"`
		} `json:"data"`
		NextCursor      *string `json:"nextCursor"`
		BackwardsCursor *string `json:"backwardsCursor"`
	}
	if err := json.Unmarshal(rawResult, &page); err != nil {
		b.Fatalf("preflight claude history result decode failed: %v", err)
	}
	if len(page.Data) != 1 || page.Data[0].ID != "turn-bench-001" || page.Data[0].ItemsView != "full" ||
		page.Data[0].Status != "completed" || !bytes.Equal(bytes.TrimSpace(page.Data[0].Error), []byte("null")) {
		b.Fatalf("preflight claude history turn fields mismatch: %+v", page.Data)
	}
	if page.BackwardsCursor == nil || strings.TrimSpace(*page.BackwardsCursor) == "" {
		b.Fatalf("preflight claude history response missing backwardsCursor")
	}
	if wantNextCursor == "" {
		if page.NextCursor != nil {
			b.Fatalf("preflight claude history response nextCursor=%q want=null", *page.NextCursor)
		}
		return
	}
	if page.NextCursor == nil || *page.NextCursor != wantNextCursor {
		b.Fatalf("preflight claude history response nextCursor=%v want=%q", page.NextCursor, wantNextCursor)
	}
}

func assertBenchPolicyContinuationState(b *testing.B, policy *appServerGatewayPolicy, wantCursor string) {
	b.Helper()
	now := time.Now()
	policy.mu.Lock()
	defer policy.mu.Unlock()
	if wantCursor == "" {
		if len(policy.historyContinuations) != 0 {
			b.Fatalf("expected 0 history continuations for terminal page, got %d", len(policy.historyContinuations))
		}
		return
	}
	if len(policy.historyContinuations) != 1 {
		b.Fatalf("expected 1 history continuation for non-terminal page, got %d", len(policy.historyContinuations))
	}
	for key, exp := range policy.historyContinuations {
		if !strings.Contains(key, wantCursor) || !exp.After(now) {
			b.Fatalf("unexpected continuation entry key=%q exp=%v", key, exp)
		}
	}
}

func benchNearestRankPercentile(ordered []time.Duration, p int) time.Duration {
	idx := (len(ordered)*p+99)/100 - 1
	if idx < 0 {
		idx = 0
	}
	if idx >= len(ordered) {
		idx = len(ordered) - 1
	}
	return ordered[idx]
}

func reportBenchLatencyPercentiles(b *testing.B, samples []time.Duration) {
	b.Helper()
	if len(samples) == 0 {
		return
	}
	ordered := slices.Clone(samples)
	slices.Sort(ordered)
	p50 := benchNearestRankPercentile(ordered, 50)
	p95 := benchNearestRankPercentile(ordered, 95)
	b.ReportMetric(float64(p50)/float64(time.Millisecond), "p50-ms/op")
	b.ReportMetric(float64(p95)/float64(time.Millisecond), "p95-ms/op")
	b.ReportMetric(float64(len(ordered)), "samples")
}

// BenchmarkCodexBrokerInboundDelta 测量 Codex broker 单条 delta 帧的上游入站完整路径。
func BenchmarkCodexBrokerInboundDelta(b *testing.B) {
	cases := []struct {
		name       string
		attached   bool
		deltaBytes int
	}{
		{name: "sink-attached/128B", attached: true, deltaBytes: 128},
		{name: "sink-attached/2KiB", attached: true, deltaBytes: 2 << 10},
		{name: "sink-offline/128B", attached: false, deltaBytes: 128},
	}
	for _, tc := range cases {
		b.Run(tc.name, func(b *testing.B) {
			router, policy, connMonitor := newBenchGatewayRouterAndPolicy(b, appServerRuntimeCodexID)
			broker := &codexGatewayBroker{
				router:               router,
				key:                  "bench-session",
				policy:               policy,
				activeTurns:          map[brokerTurnKey]struct{}{},
				startingTurns:        map[string]*brokerStartingTurn{},
				queuedTurns:          map[brokerQueuedMessageKey]*brokerQueuedMessage{},
				queuedAttempts:       map[string]*brokerQueuedAttempt{},
				deferredUnsubscribes: map[string]struct{}{},
				subscriptionReleases: map[string]*brokerSubscriptionRelease{},
				pending:              map[string][]byte{},
				pendingDelivered:     map[string]*codexGatewaySink{},
			}
			var drain *benchWSDrain
			if tc.attached {
				pair := newBenchWSPair(b)
				drain = startBenchWSDrain(b, pair.client)
				var writeMu sync.Mutex
				sink := newCodexGatewaySink(pair.server, &writeMu, connMonitor)
				sink.gen = 1
				broker.sink = sink
				broker.activeSinkGen.Store(1)
			} else {
				// 离线增量属于尚未结束的回合，否则 broker 会按空闲会话关闭上游。
				broker.activeTurns[brokerTurnKey{threadID: benchGatewayThreadID, turnID: "turn-bench-001"}] = struct{}{}
			}
			payload := makeBenchDeltaNotification(b, tc.deltaBytes, 0)

			// 预检确保帧走转发路径而非被策略静默丢弃。
			var sent int64
			if stop := broker.handleUpstreamFrame(websocket.TextMessage, payload); stop {
				b.Fatal("preflight broker.handleUpstreamFrame unexpectedly requested stop")
			}
			if drain != nil {
				sent = 1
				drain.waitAndVerify(b, sent)
			}

			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			for b.Loop() {
				if stop := broker.handleUpstreamFrame(websocket.TextMessage, payload); stop {
					b.Fatal("broker.handleUpstreamFrame unexpectedly requested stop")
				}
				if drain != nil {
					sent++
					if drain.failed.Load() {
						b.Fatalf("broker websocket drain failed during loop: %v", drain.err())
					}
				}
			}
			if drain != nil {
				drain.waitAndVerify(b, sent)
				drain.stop()
			}
		})
	}
}

// BenchmarkCodexBrokerHistoryPage 覆盖已授权历史页从响应认领到客户端写入的路径。
func BenchmarkCodexBrokerHistoryPage(b *testing.B) {
	router, policy, monitor := newBenchGatewayRouterAndPolicy(b, appServerRuntimeCodexID)
	router.historyMedia = newAppServerHistoryMediaStore()
	router.historyOutput = newAppServerHistoryOutputStore()
	pair := newBenchWSPair(b)
	sink := newCodexGatewaySink(pair.server, &sync.Mutex{}, monitor)
	sink.gen = 1
	broker := &codexGatewayBroker{router: router, policy: policy, sink: sink}
	broker.activeSinkGen.Store(sink.gen)

	request := []byte(`{"id":42,"method":"thread/turns/list","params":{"threadId":"` + benchGatewayThreadID + `","limit":20,"itemsView":"full"}}`)
	payload := []byte(`{"id":42,"result":{"data":[{"id":"turn-bench-001","status":"completed","items":[{"type":"agentMessage","id":"msg","text":"` +
		strings.Repeat("message ", 1<<17) + `"}]}],"nextCursor":"older"}}`)
	resetAndRegisterBenchHistoryRequest(b, router, policy, request)
	received := startBenchWSReadOne(pair.client, benchWSReadTimeout)
	if broker.handleUpstreamFrame(websocket.TextMessage, payload) {
		b.Fatal("unexpected stop on preflight")
	}
	if got := <-received; got.err != nil || !bytes.Equal(got.data, payload) {
		b.Fatalf("unexpected preflight page, bytes=%d err=%v", len(got.data), got.err)
	}
	assertBenchPolicyPendingEmpty(b, policy)
	assertBenchPolicyContinuationState(b, policy, "older")
	drain := startBenchWSDrain(b, pair.client)
	var sent int64
	b.SetBytes(int64(len(payload)))
	b.ReportAllocs()
	for b.Loop() {
		b.StopTimer()
		resetAndRegisterBenchHistoryRequest(b, router, policy, request)
		b.StartTimer()
		if broker.handleUpstreamFrame(websocket.TextMessage, payload) || drain.failed.Load() {
			b.Fatalf("history forwarding interrupted: %v", drain.err())
		}
		sent++
	}
	drain.waitAndVerify(b, sent)
	assertBenchPolicyPendingEmpty(b, policy)
	assertBenchPolicyContinuationState(b, policy, "older")
	drain.stop()
}

// BenchmarkCodexProxyCopyFrame 测量 1:1 代理 copyWebSocketFrames 转发路径（含 3 次 logSessionListStage）。
func BenchmarkCodexProxyCopyFrame(b *testing.B) {
	for _, tc := range []struct {
		name       string
		deltaBytes int
	}{
		{name: "delta/128B", deltaBytes: 128},
		{name: "delta/2KiB", deltaBytes: 2 << 10},
	} {
		b.Run(tc.name, func(b *testing.B) {
			_, policy, connMonitor := newBenchGatewayRouterAndPolicy(b, appServerRuntimeCodexID)
			upstreamPair := newBenchWSPair(b)
			clientPair := newBenchWSPair(b)
			ctx, cancel := context.WithCancel(context.Background())
			var upstreamWriteMu, clientWriteMu sync.Mutex
			done := make(chan string, 1)
			go func() {
				done <- copyWebSocketFrames(ctx, upstreamPair.server, clientPair.server, &upstreamWriteMu, &clientWriteMu, policy, connMonitor)
			}()
			b.Cleanup(func() {
				cancel()
				_ = upstreamPair.client.Close()
				_ = upstreamPair.server.Close()
				_ = clientPair.server.Close()
				_ = clientPair.client.Close()
				<-done
			})

			payload := makeBenchDeltaNotification(b, tc.deltaBytes, 0)
			preflightCh := startBenchWSReadOne(clientPair.client, benchWSReadTimeout)
			if err := upstreamPair.client.WriteMessage(websocket.TextMessage, payload); err != nil {
				b.Fatalf("preflight write failed: %v", err)
			}
			if preflight := <-preflightCh; preflight.err != nil || len(preflight.data) != len(payload) {
				b.Fatalf("preflight read mismatch len=%d want=%d err=%v", len(preflight.data), len(payload), preflight.err)
			}

			var sent, received int64
			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			for b.Loop() {
				if err := upstreamPair.client.WriteMessage(websocket.TextMessage, payload); err != nil {
					b.Fatalf("upstream write failed: %v", err)
				}
				sent++
				_, got, err := readBenchWSMessage(clientPair.client, benchWSReadTimeout)
				if err != nil {
					b.Fatalf("client read failed: %v", err)
				}
				if len(got) != len(payload) {
					b.Fatalf("client read length mismatch: got=%d want=%d", len(got), len(payload))
				}
				received++
			}
			if sent == 0 || received != sent {
				b.Fatalf("proxy frame count mismatch: received=%d sent=%d", received, sent)
			}
			select {
			case reason := <-done:
				done <- reason
				b.Fatalf("copyWebSocketFrames exited early: %s", reason)
			default:
			}
		})
	}
}

// BenchmarkClaudeBridgeForwardFrame 测量 forwardClaudeBridgeFrame。
func BenchmarkClaudeBridgeForwardFrame(b *testing.B) {
	historyRequestPayload := func(b *testing.B, limit int) []byte {
		b.Helper()
		raw, err := json.Marshal(map[string]any{
			"id":     benchClaudeHistoryRequestID,
			"method": "thread/turns/list",
			"params": map[string]any{
				"threadId":      benchGatewayThreadID,
				"limit":         limit,
				"sortDirection": "desc",
				"itemsView":     "full",
			},
		})
		if err != nil {
			b.Fatalf("marshal claude history request: %v", err)
		}
		return raw
	}

	largeHistoryResponse := func(b *testing.B, size int, nextCursor string, backwardsPos int) []byte {
		b.Helper()
		// 对齐 bridges/appserver-kit（frames.ts:75、history.ts:61）与 bridges/claude-sdk（history.ts:222,254）
		// 的真实 thread/turns/list 响应结构（不带 _alleycat_seq，含完整 Turn/Item 字段与 error: null）。
		var nextCursorVal any
		if nextCursor != "" {
			nextCursorVal = nextCursor
		}
		raw, err := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      benchClaudeHistoryRequestID,
			"result": map[string]any{
				"data": []map[string]any{
					{
						"id":         "turn-bench-001",
						"rootTurnId": nil,
						"items": []map[string]any{
							{
								"type":           "agentMessage",
								"id":             "item-large-1",
								"text":           strings.Repeat("m", size),
								"phase":          nil,
								"memoryCitation": nil,
								"delivery":       nil,
								"questions":      nil,
							},
						},
						"itemsView":   "full",
						"status":      "completed",
						"error":       nil,
						"startedAt":   int64(1775808000),
						"completedAt": int64(1775808002),
						"durationMs":  int64(2000),
					},
				},
				"nextCursor":      nextCursorVal,
				"backwardsCursor": encodeBenchClaudeCursor(b, "turn-bench-001", backwardsPos, true),
			},
		})
		if err != nil {
			b.Fatalf("marshal large history response frame: %v", err)
		}
		return raw
	}

	continuationCursor := encodeBenchClaudeCursor(b, "turn-bench-001", 0, false)
	cases := []struct {
		name           string
		historyRequest bool
		requestLimit   int
		nextCursor     string
		payload        func(*testing.B) []byte
	}{
		{name: "delta/256B", payload: func(b *testing.B) []byte { return makeBenchDeltaNotification(b, 256, 7) }},
		{
			name:           "history-page/1MiB",
			historyRequest: true,
			requestLimit:   20,
			payload:        func(b *testing.B) []byte { return largeHistoryResponse(b, 1<<20, "", 0) },
		},
		{
			name:           "history-page-continuation/1MiB",
			historyRequest: true,
			requestLimit:   1,
			nextCursor:     continuationCursor,
			payload:        func(b *testing.B) []byte { return largeHistoryResponse(b, 1<<20, continuationCursor, 1) },
		},
	}
	for _, tc := range cases {
		b.Run(tc.name, func(b *testing.B) {
			router, policy, connMonitor := newBenchGatewayRouterAndPolicy(b, appServerRuntimeClaudeID)
			var reqPayload []byte
			if tc.historyRequest {
				router.historyMedia = newAppServerHistoryMediaStore()
				router.historyOutput = newAppServerHistoryOutputStore()
				reqPayload = historyRequestPayload(b, tc.requestLimit)
				resetAndRegisterBenchHistoryRequest(b, router, policy, reqPayload)
			}
			pair := newBenchWSPair(b)
			var writeMu sync.Mutex
			payload := tc.payload(b)

			preflightCh := startBenchWSReadOne(pair.client, benchWSReadTimeout)
			reason, stop := forwardClaudeBridgeFrame(payload, pair.server, &writeMu, policy, connMonitor, nil)
			if stop || reason != "" {
				b.Fatalf("preflight forwardClaudeBridgeFrame failed: reason=%q stop=%v", reason, stop)
			}
			preflight := <-preflightCh
			if preflight.err != nil || len(preflight.data) != len(payload) {
				b.Fatalf("preflight forwarded frame mismatch: len=%d want=%d err=%v", len(preflight.data), len(payload), preflight.err)
			}
			if tc.historyRequest {
				assertBenchClaudeHistoryResponseEnvelope(b, preflight.data, benchClaudeHistoryRequestID, tc.nextCursor)
				assertBenchPolicyPendingEmpty(b, policy)
				assertBenchPolicyContinuationState(b, policy, tc.nextCursor)
			}

			drain := startBenchWSDrain(b, pair.client)
			var sent int64
			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			for b.Loop() {
				if tc.historyRequest {
					b.StopTimer()
					resetAndRegisterBenchHistoryRequest(b, router, policy, reqPayload)
					b.StartTimer()
				}
				reason, stop := forwardClaudeBridgeFrame(payload, pair.server, &writeMu, policy, connMonitor, nil)
				if stop || reason != "" {
					b.Fatalf("forwardClaudeBridgeFrame failed: reason=%q stop=%v", reason, stop)
				}
				sent++
				if drain.failed.Load() {
					b.Fatalf("claude bridge websocket drain failed during loop: %v", drain.err())
				}
			}
			drain.waitAndVerify(b, sent)
			if tc.historyRequest {
				assertBenchPolicyPendingEmpty(b, policy)
				assertBenchPolicyContinuationState(b, policy, tc.nextCursor)
			}
			drain.stop()
		})
	}
}

// BenchmarkCompactJSONLine 测量 compactJSONLine 在不同体积的单行与多行 JSON 下的耗时与分配。
func BenchmarkCompactJSONLine(b *testing.B) {
	sizes := []struct {
		name  string
		bytes int
	}{
		{name: "1KiB", bytes: 1 << 10},
		{name: "64KiB", bytes: 64 << 10},
		{name: "1MiB", bytes: 1 << 20},
	}
	for _, sz := range sizes {
		for _, multiline := range []bool{false, true} {
			mode := "single-line"
			if multiline {
				mode = "multiline"
			}
			b.Run(sz.name+"/"+mode, func(b *testing.B) {
				payload := makeBenchCompactJSONPayload(b, sz.bytes, multiline)
				out, err := compactJSONLine(payload)
				if err != nil || len(out) == 0 || bytes.IndexByte(out, '\n') != -1 {
					b.Fatalf("preflight compactJSONLine failed: len=%d err=%v", len(out), err)
				}
				b.SetBytes(int64(len(payload)))
				b.ReportAllocs()
				for b.Loop() {
					compacted, err := compactJSONLine(payload)
					if err != nil || len(compacted) == 0 {
						b.Fatalf("compactJSONLine failed: err=%v", err)
					}
				}
			})
		}
	}
}

// BenchmarkHistoryResponseRewrite 测量历史响应首次改写（空缓存下内联图片脱敏与不同正文大工具输出脱水）。
func BenchmarkHistoryResponseRewrite(b *testing.B) {
	for _, tc := range []struct {
		name  string
		bytes int
	}{
		{name: "1MiB", bytes: 1 << 20},
		{name: "4MiB", bytes: 4 << 20},
	} {
		b.Run(tc.name, func(b *testing.B) {
			router := &Router{
				historyMedia:  newAppServerHistoryMediaStore(),
				historyOutput: newAppServerHistoryOutputStore(),
			}
			payload, commandCount := makeBenchHistoryResponse(b, tc.bytes)

			redacted, redactedChanged := router.redactInlineHistoryImagesInGatewayResponse(payload)
			if !redactedChanged {
				b.Fatal("expected inline PNG image to be redacted")
			}
			dehydrated, dehydratedChanged := router.dehydrateHistoryOutputs(redacted, appServerHistoryInlineOutputBytes)
			if !dehydratedChanged || len(dehydrated) >= len(redacted) {
				b.Fatalf("expected commandExecution output to be dehydrated (before=%d after=%d)", len(redacted), len(dehydrated))
			}
			// 同一缓存会复用引用 ID，先验证合并路径和分步改写逐字节一致。
			if got := router.rewriteHistoryResponse(payload, false); !bytes.Equal(got, dehydrated) {
				b.Fatal("combined history rewrite differs from separate rewrites")
			}
			if got := len(router.historyMedia.entries); got != 1 {
				b.Fatalf("expected 1 distinct history media entry, got %d", got)
			}
			if got := len(router.historyOutput.entries); got != commandCount {
				b.Fatalf("expected %d distinct history output entries, got %d", commandCount, got)
			}

			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			for b.Loop() {
				b.StopTimer()
				router.historyMedia = newAppServerHistoryMediaStore()
				router.historyOutput = newAppServerHistoryOutputStore()
				b.StartTimer()

				if got := router.rewriteHistoryResponse(payload, false); len(got) != len(dehydrated) {
					b.Fatalf("unexpected rewritten page length: got %d want %d", len(got), len(dehydrated))
				}
			}
			if got := len(router.historyMedia.entries); got != 1 {
				b.Fatalf("post-loop expected 1 distinct history media entry, got %d", got)
			}
			if got := len(router.historyOutput.entries); got != commandCount {
				b.Fatalf("post-loop expected %d distinct history output entries, got %d", commandCount, got)
			}
		})
	}
}

// BenchmarkHarnessStreamWriteItem 测量 DeepSeek Harness 中继 writeItem 载体编码与写出路径。
func BenchmarkHarnessStreamWriteItem(b *testing.B) {
	for _, tc := range []struct {
		name  string
		bytes int
	}{
		{name: "1KiB", bytes: 1 << 10},
		{name: "64KiB", bytes: 64 << 10},
	} {
		b.Run(tc.name, func(b *testing.B) {
			pair := newBenchWSPair(b)
			stream := &harnessNativeWSStream{
				streamID: "stream-bench",
				endpoint: "session/follow",
			}
			conn := &harnessNativeStreamConn{
				conn:    pair.server,
				streams: map[string]*harnessNativeWSStream{stream.streamID: stream},
			}
			value, err := json.Marshal(map[string]any{
				"seq":  1,
				"kind": "assistant_delta",
				"text": strings.Repeat("d", tc.bytes),
			})
			if err != nil {
				b.Fatalf("marshal harness item value: %v", err)
			}

			// 预检校验载体线格式包含 type=item 与 streamId。
			preflightCh := startBenchWSReadOne(pair.client, benchWSReadTimeout)
			conn.writeItem(stream, json.RawMessage(value))
			preflight := <-preflightCh
			if preflight.err != nil || !bytes.Contains(preflight.data, []byte(`"type":"item"`)) || !bytes.Contains(preflight.data, []byte(`"streamId":"stream-bench"`)) {
				b.Fatalf("preflight harness carrier invalid: got=%s err=%v", string(preflight.data), preflight.err)
			}
			drain := startBenchWSDrain(b, pair.client)

			rawValue := json.RawMessage(value)
			var sent int64
			b.SetBytes(int64(len(rawValue)))
			b.ReportAllocs()
			for b.Loop() {
				conn.writeItem(stream, rawValue)
				sent++
				if drain.failed.Load() {
					b.Fatalf("harness websocket drain failed during loop: %v", drain.err())
				}
			}
			drain.waitAndVerify(b, sent)
			drain.stop()
		})
	}
}

func writeBenchScript(b *testing.B, path, body string) {
	b.Helper()
	if err := os.WriteFile(path, []byte(body), 0o755); err != nil {
		b.Fatalf("write fake script %s: %v", path, err)
	}
}

func newBenchConfigProbeRouter(b *testing.B) *Router {
	b.Helper()
	if runtime.GOOS == "windows" {
		b.Skip("shell script fixture requires unix")
	}
	dir := b.TempDir()
	claudeAdapter := filepath.Join(dir, "mimi-claude-adapter")
	claudeCLI := filepath.Join(dir, "claude")
	agyAdapter := filepath.Join(dir, "mimi-agy-adapter")
	agyCLI := filepath.Join(dir, "agy")

	writeBenchScript(b, claudeAdapter, fmt.Sprintf(`#!/bin/sh
case "$1" in
  --version)
    echo "mimi-claude-adapter 0.3.0"
    ;;
  --capabilities)
    sleep %s
    echo '{"name":"mimi-claude-adapter","version":"0.3.0","methods":["initialize","thread/list","thread/start","turn/start","model/list"],"fullAccess":true,"claudeCode":{"minimumVersion":"1.0.0"}}'
    ;;
  *)
    exit 1
    ;;
esac
`, benchConfigProbeDelaySeconds))

	writeBenchScript(b, claudeCLI, `#!/bin/sh
if [ "$1" = "--version" ]; then
  echo "2.0.0 (Claude Code)"
  exit 0
fi
exit 0
`)

	writeBenchScript(b, agyAdapter, fmt.Sprintf(`#!/bin/sh
case "$1" in
  --version)
    echo "mimi-agy-adapter 0.1.0"
    ;;
  --capabilities)
    sleep %s
    echo '{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize","thread/list","thread/start","turn/start","model/list"],"fullAccess":true,"agy":{"minimumVersion":"1.5.0"}}'
    ;;
  *)
    exit 1
    ;;
esac
`, benchConfigProbeDelaySeconds))

	writeBenchScript(b, agyCLI, `#!/bin/sh
case "$1" in
  --version)
    echo "1.5.13"
    ;;
  models)
    echo "gemini-2.5-pro"
    ;;
esac
exit 0
`)

	projectConfigs := make([]config.ProjectConfig, 5)
	for i := range projectConfigs {
		id := fmt.Sprintf("bench-proj-%d", i)
		projectConfigs[i] = config.ProjectConfig{
			ID:   id,
			Path: makeThreadListProjectDirectory(b, dir, id),
		}
	}
	registry, err := projects.NewRegistry(projectConfigs)
	if err != nil {
		b.Fatalf("new projects registry: %v", err)
	}

	router := &Router{
		cfg: config.Config{
			Listen:   "127.0.0.1:8787",
			Projects: projectConfigs,
			Claude: config.ClaudeConfig{
				Enabled:   true,
				BridgeBin: claudeAdapter,
				Env: map[string]string{
					"PATH":                     dir + ":/bin:/usr/bin",
					"CLAUDE_BRIDGE_CLAUDE_BIN": claudeCLI,
				},
			},
			Agy: config.AgyConfig{
				Enabled:               true,
				AdapterBin:            agyAdapter,
				MaxConcurrentSessions: 3,
				Env: map[string]string{
					"PATH":                    dir + ":/bin:/usr/bin",
					agybridge.AgyBinaryEnvKey: agyCLI,
				},
			},
		},
		projects:   registry,
		agyAdapter: newAgyAdapterSupervisor(),
	}
	return router
}

func invokeBenchAppServerConfig(b *testing.B, router *Router, verifyReady bool) time.Duration {
	b.Helper()
	req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:8787/api/app-server/config", nil)
	rec := httptest.NewRecorder()
	started := time.Now()
	router.appServerConfigHandler(rec, req)
	elapsed := time.Since(started)
	if rec.Code != http.StatusOK {
		b.Fatalf("GET /api/app-server/config status=%d body=%s", rec.Code, rec.Body.String())
	}
	if verifyReady {
		var resp appServerConfigResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
			b.Fatalf("decode config response: %v", err)
		}
		readyCount := 0
		for _, ch := range resp.Channels {
			if (ch.ID == appServerRuntimeClaudeID || ch.ID == appServerRuntimeAgyID) && ch.GatewayAvailable && ch.Bridge != nil && ch.Bridge.Healthy {
				readyCount++
			}
		}
		if readyCount != 2 {
			b.Fatalf("expected both claude and agy channels ready, got %d: %s", readyCount, rec.Body.String())
		}
	}
	return elapsed
}

func resetBenchConfigProbes(router *Router, cold bool) {
	staleAt := time.Now().UTC().Add(-time.Minute)
	router.claudeMu.Lock()
	if cold {
		router.claudeProbe = appServerBridgeProbe{}
	} else {
		router.claudeProbe.CheckedAt = staleAt
	}
	router.claudeMu.Unlock()

	if cold {
		router.claudeCode.mu.Lock()
		router.claudeCode.checkedAt = time.Time{}
		router.claudeCode.info = nil
		router.claudeCode.override = ""
		router.claudeCode.request.Name = ""
		router.claudeCode.mu.Unlock()
	}

	router.agyMu.Lock()
	if cold {
		router.agyProbe = agyAdapterProbe{}
		router.agyAuth = agyAuthProbeCache{}
	} else {
		router.agyProbe.CheckedAt = staleAt
	}
	router.agyMu.Unlock()
}

func runBenchConfigStaleBatch(b *testing.B, router *Router, concurrency int, batch []time.Duration, codes []int) {
	b.Helper()
	resetBenchConfigProbes(router, false)
	startGate := make(chan struct{})
	var readyWG sync.WaitGroup
	var doneWG sync.WaitGroup
	readyWG.Add(concurrency)
	doneWG.Add(concurrency)
	for i := range concurrency {
		go func(idx int) {
			defer doneWG.Done()
			req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:8787/api/app-server/config", nil)
			rec := httptest.NewRecorder()
			readyWG.Done()
			<-startGate
			started := time.Now()
			router.appServerConfigHandler(rec, req)
			batch[idx] = time.Since(started)
			codes[idx] = rec.Code
		}(i)
	}
	readyWG.Wait()
	close(startGate)
	doneWG.Wait()
	for i, code := range codes {
		if code != http.StatusOK {
			b.Fatalf("concurrent stale config[%d] status=%d", i, code)
		}
	}
}

// BenchmarkAppServerConfigStaleProbe 为 M1.2（O3b）提供离线确定性基线：
// 使用本地隔离假 Claude / agy 适配器脚本（各自 --capabilities 延迟 25ms，串行共约 50ms+），
// 分别采集冷态（cold）、热态（warm）、单路过期（stale/c1）与 4 并发过期（stale/c4）数据：
// b.Loop() 仅测均值与分配，逐请求 p50-ms/op 与 p95-ms/op 在计时外按固定批数独立采集。
func BenchmarkAppServerConfigStaleProbe(b *testing.B) {
	prevLogOut := log.Writer()
	log.SetOutput(io.Discard)
	b.Cleanup(func() { log.SetOutput(prevLogOut) })

	b.Run("cold", func(b *testing.B) {
		router := newBenchConfigProbeRouter(b)
		_ = invokeBenchAppServerConfig(b, router, true)

		b.ReportAllocs()
		for b.Loop() {
			b.StopTimer()
			resetBenchConfigProbes(router, true)
			b.StartTimer()
			_ = invokeBenchAppServerConfig(b, router, false)
		}

		// 在计时循环外按固定样本量采集逐请求分位数，避免样本数随 -benchtime 漂移。
		samples := make([]time.Duration, benchConfigColdSamples)
		for i := range samples {
			resetBenchConfigProbes(router, true)
			samples[i] = invokeBenchAppServerConfig(b, router, false)
		}
		reportBenchLatencyPercentiles(b, samples)
	})

	b.Run("warm", func(b *testing.B) {
		router := newBenchConfigProbeRouter(b)
		_ = invokeBenchAppServerConfig(b, router, true)
		// 固定缓存有效期，避免长 -benchtime 运行中途因 5s TTL 到期混入过期态样本。
		future := time.Now().UTC().Add(time.Hour)
		router.claudeMu.Lock()
		router.claudeProbe.CheckedAt = future
		router.claudeMu.Unlock()
		router.agyMu.Lock()
		router.agyProbe.CheckedAt = future
		router.agyAuth.checkedAt = future
		router.agyMu.Unlock()
		for range benchConfigWarmupCalls {
			_ = invokeBenchAppServerConfig(b, router, false)
		}

		b.ReportAllocs()
		for b.Loop() {
			_ = invokeBenchAppServerConfig(b, router, false)
		}

		samples := make([]time.Duration, benchConfigWarmSamples)
		for i := range samples {
			samples[i] = invokeBenchAppServerConfig(b, router, false)
		}
		reportBenchLatencyPercentiles(b, samples)
	})

	b.Run("stale/c1", func(b *testing.B) {
		router := newBenchConfigProbeRouter(b)
		_ = invokeBenchAppServerConfig(b, router, true)

		b.ReportAllocs()
		for b.Loop() {
			b.StopTimer()
			resetBenchConfigProbes(router, false)
			b.StartTimer()
			_ = invokeBenchAppServerConfig(b, router, false)
		}

		samples := make([]time.Duration, benchConfigStaleC1Samples)
		for i := range samples {
			resetBenchConfigProbes(router, false)
			samples[i] = invokeBenchAppServerConfig(b, router, false)
		}
		reportBenchLatencyPercentiles(b, samples)
	})

	b.Run("stale/c4", func(b *testing.B) {
		const concurrency = 4
		router := newBenchConfigProbeRouter(b)
		_ = invokeBenchAppServerConfig(b, router, true)
		batch := make([]time.Duration, concurrency)
		codes := make([]int, concurrency)

		b.ReportAllocs()
		for b.Loop() {
			b.StopTimer()
			resetBenchConfigProbes(router, false)
			startGate := make(chan struct{})
			var readyWG sync.WaitGroup
			var doneWG sync.WaitGroup
			readyWG.Add(concurrency)
			doneWG.Add(concurrency)
			for i := range concurrency {
				go func(idx int) {
					defer doneWG.Done()
					req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:8787/api/app-server/config", nil)
					rec := httptest.NewRecorder()
					readyWG.Done()
					<-startGate
					router.appServerConfigHandler(rec, req)
					codes[idx] = rec.Code
				}(i)
			}
			readyWG.Wait()
			b.StartTimer()

			close(startGate)
			doneWG.Wait()

			b.StopTimer()
			for i, code := range codes {
				if code != http.StatusOK {
					b.Fatalf("concurrent stale config[%d] status=%d", i, code)
				}
			}
			b.StartTimer()
		}

		samples := make([]time.Duration, 0, benchConfigStaleC4Batches*concurrency)
		for range benchConfigStaleC4Batches {
			runBenchConfigStaleBatch(b, router, concurrency, batch, codes)
			samples = append(samples, batch...)
		}
		reportBenchLatencyPercentiles(b, samples)
	})
}
