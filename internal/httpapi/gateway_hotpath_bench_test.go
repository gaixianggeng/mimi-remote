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
	benchConfigProbeDelaySeconds = "0.025"
	benchConfigWarmupCalls       = 4
	benchConfigWarmSamples       = 64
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

func startBenchWSDrain(b *testing.B, conn *websocket.Conn) *atomic.Int64 {
	b.Helper()
	var received atomic.Int64
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			if _, _, err := conn.ReadMessage(); err != nil {
				return
			}
			received.Add(1)
		}
	}()
	b.Cleanup(func() {
		_ = conn.Close()
		wg.Wait()
	})
	return &received
}

func waitBenchCount(b *testing.B, counter *atomic.Int64, want int64) {
	b.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for counter.Load() < want {
		if time.Now().After(deadline) {
			b.Fatalf("timed out waiting for forwarded frames: got=%d want>=%d", counter.Load(), want)
		}
		time.Sleep(time.Millisecond)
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

func makeBenchHistoryResponse(b *testing.B, targetBytes int) []byte {
	b.Helper()
	imgDim := 220
	if targetBytes >= 4<<20 {
		imgDim = 420
	}
	imageDataURL := makeBenchPNGDataURL(b, imgDim, imgDim)
	outputChunk := strings.Repeat("PASS internal/httpapi TestBench (0.01s)\n", 2048) // ~80 KiB (> 64 KiB)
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
	return raw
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
			var received *atomic.Int64
			if tc.attached {
				pair := newBenchWSPair(b)
				received = startBenchWSDrain(b, pair.client)
				var writeMu sync.Mutex
				sink := newCodexGatewaySink(pair.server, &writeMu, connMonitor)
				sink.gen = 1
				broker.sink = sink
				broker.activeSinkGen.Store(1)
			}
			payload := makeBenchDeltaNotification(b, tc.deltaBytes, 0)

			// 预检确保帧走转发路径而非被策略静默丢弃。
			if stop := broker.handleUpstreamFrame(websocket.TextMessage, payload); stop {
				b.Fatal("preflight broker.handleUpstreamFrame unexpectedly requested stop")
			}
			if received != nil {
				waitBenchCount(b, received, 1)
			}

			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			for b.Loop() {
				if stop := broker.handleUpstreamFrame(websocket.TextMessage, payload); stop {
					b.Fatal("broker.handleUpstreamFrame unexpectedly requested stop")
				}
			}
		})
	}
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
			if err := upstreamPair.client.WriteMessage(websocket.TextMessage, payload); err != nil {
				b.Fatalf("preflight write failed: %v", err)
			}
			if _, got, err := clientPair.client.ReadMessage(); err != nil || len(got) != len(payload) {
				b.Fatalf("preflight read mismatch len=%d want=%d err=%v", len(got), len(payload), err)
			}

			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			for b.Loop() {
				if err := upstreamPair.client.WriteMessage(websocket.TextMessage, payload); err != nil {
					b.Fatalf("upstream write failed: %v", err)
				}
				if _, _, err := clientPair.client.ReadMessage(); err != nil {
					b.Fatalf("client read failed: %v", err)
				}
			}
		})
	}
}

// BenchmarkClaudeBridgeForwardFrame 测量 forwardClaudeBridgeFrame（含 M1.5 待消除的整帧 slice 拷贝）。
func BenchmarkClaudeBridgeForwardFrame(b *testing.B) {
	largeCompleted := func(b *testing.B, size int) []byte {
		b.Helper()
		raw, err := json.Marshal(map[string]any{
			"method":             "item/completed",
			claudeBridgeSeqField: uint64(42),
			"params": map[string]any{
				"threadId": benchGatewayThreadID,
				"turnId":   "turn-bench-001",
				"item": map[string]any{
					"id":   "item-large-1",
					"type": "agentMessage",
					"text": strings.Repeat("m", size),
				},
			},
		})
		if err != nil {
			b.Fatalf("marshal large completed frame: %v", err)
		}
		return raw
	}

	cases := []struct {
		name    string
		payload func(*testing.B) []byte
	}{
		{name: "delta/256B", payload: func(b *testing.B) []byte { return makeBenchDeltaNotification(b, 256, 7) }},
		{name: "history-page/1MiB", payload: func(b *testing.B) []byte { return largeCompleted(b, 1<<20) }},
	}
	for _, tc := range cases {
		b.Run(tc.name, func(b *testing.B) {
			_, policy, connMonitor := newBenchGatewayRouterAndPolicy(b, appServerRuntimeClaudeID)
			pair := newBenchWSPair(b)
			received := startBenchWSDrain(b, pair.client)
			var writeMu sync.Mutex
			payload := tc.payload(b)

			reason, stop := forwardClaudeBridgeFrame(payload, pair.server, &writeMu, policy, connMonitor, nil)
			if stop || reason != "" {
				b.Fatalf("preflight forwardClaudeBridgeFrame failed: reason=%q stop=%v", reason, stop)
			}
			waitBenchCount(b, received, 1)

			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			for b.Loop() {
				reason, stop := forwardClaudeBridgeFrame(payload, pair.server, &writeMu, policy, connMonitor, nil)
				if stop || reason != "" {
					b.Fatalf("forwardClaudeBridgeFrame failed: reason=%q stop=%v", reason, stop)
				}
			}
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

// BenchmarkHistoryResponseRewrite 测量历史响应内联图片脱敏与大工具输出脱水连续两遍改写路径。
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
			payload := makeBenchHistoryResponse(b, tc.bytes)

			redacted, redactedChanged := router.redactInlineHistoryImagesInGatewayResponse(payload)
			if !redactedChanged {
				b.Fatal("expected inline PNG image to be redacted")
			}
			dehydrated, dehydratedChanged := router.dehydrateHistoryOutputs(redacted, appServerHistoryInlineOutputBytes)
			if !dehydratedChanged || len(dehydrated) >= len(redacted) {
				b.Fatalf("expected commandExecution output to be dehydrated (before=%d after=%d)", len(redacted), len(dehydrated))
			}

			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			for b.Loop() {
				step1, ok1 := router.redactInlineHistoryImagesInGatewayResponse(payload)
				if !ok1 {
					b.Fatal("redactInlineHistoryImagesInGatewayResponse did not redact")
				}
				if _, ok2 := router.dehydrateHistoryOutputs(step1, appServerHistoryInlineOutputBytes); !ok2 {
					b.Fatal("dehydrateHistoryOutputs did not dehydrate")
				}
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
			conn.writeItem(stream, json.RawMessage(value))
			_, got, err := pair.client.ReadMessage()
			if err != nil || !bytes.Contains(got, []byte(`"type":"item"`)) || !bytes.Contains(got, []byte(`"streamId":"stream-bench"`)) {
				b.Fatalf("preflight harness carrier invalid: got=%s err=%v", string(got), err)
			}
			_ = startBenchWSDrain(b, pair.client)

			rawValue := json.RawMessage(value)
			b.SetBytes(int64(len(rawValue)))
			b.ReportAllocs()
			for b.Loop() {
				conn.writeItem(stream, rawValue)
			}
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

// BenchmarkAppServerConfigStaleProbe 为 M1.2（O3b）提供离线确定性基线：
// 使用本地隔离假 Claude / agy 适配器脚本（各自 --capabilities 延迟 25ms，串行共约 50ms+），
// 分别采集冷态（cold）、热态（warm）、单路过期（stale/c1）与 4 并发过期（stale/c4）数据，
// 并显式输出逐请求 p50-ms/op 与 p95-ms/op。
func BenchmarkAppServerConfigStaleProbe(b *testing.B) {
	prevLogOut := log.Writer()
	log.SetOutput(io.Discard)
	b.Cleanup(func() { log.SetOutput(prevLogOut) })

	b.Run("cold", func(b *testing.B) {
		router := newBenchConfigProbeRouter(b)
		_ = invokeBenchAppServerConfig(b, router, true)
		samples := make([]time.Duration, 0, 32)

		b.ReportAllocs()
		for b.Loop() {
			b.StopTimer()
			resetBenchConfigProbes(router, true)
			b.StartTimer()

			elapsed := invokeBenchAppServerConfig(b, router, false)

			b.StopTimer()
			samples = append(samples, elapsed)
			b.StartTimer()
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
		samples := make([]time.Duration, 0, 32)

		b.ReportAllocs()
		for b.Loop() {
			b.StopTimer()
			resetBenchConfigProbes(router, false)
			b.StartTimer()

			elapsed := invokeBenchAppServerConfig(b, router, false)

			b.StopTimer()
			samples = append(samples, elapsed)
			b.StartTimer()
		}
		reportBenchLatencyPercentiles(b, samples)
	})

	b.Run("stale/c4", func(b *testing.B) {
		const concurrency = 4
		router := newBenchConfigProbeRouter(b)
		_ = invokeBenchAppServerConfig(b, router, true)
		samples := make([]time.Duration, 0, 128)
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
					started := time.Now()
					router.appServerConfigHandler(rec, req)
					batch[idx] = time.Since(started)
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
			samples = append(samples, batch...)
			b.StartTimer()
		}
		reportBenchLatencyPercentiles(b, samples)
	})
}
