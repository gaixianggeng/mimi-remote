package httpapi

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

type gatewayPipeWriter struct {
	*httptest.ResponseRecorder
	conn net.Conn
	rw   *bufio.ReadWriter
}

func (w gatewayPipeWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	return w.conn, w.rw, nil
}

// 走真实 WebSocket 握手、分帧和读写，但不依赖本机监听权限。
func newGatewayPipePair(t testing.TB) *benchWSPair {
	t.Helper()
	server, client := net.Pipe()
	t.Cleanup(func() {
		_ = server.Close()
		_ = client.Close()
	})
	dialer := websocket.Dialer{
		NetDial:          func(string, string) (net.Conn, error) { return client, nil },
		HandshakeTimeout: benchWSReadTimeout,
	}
	pair := &benchWSPair{}
	dialed := make(chan error, 1)
	go func() {
		var err error
		pair.client, _, err = dialer.Dial("ws://gateway.test/", nil)
		dialed <- err
	}()
	rw := bufio.NewReadWriter(bufio.NewReader(server), bufio.NewWriter(server))
	_ = server.SetReadDeadline(time.Now().Add(benchWSReadTimeout))
	request, err := http.ReadRequest(rw.Reader)
	if err != nil {
		t.Fatal(err)
	}
	writer := gatewayPipeWriter{httptest.NewRecorder(), server, rw}
	pair.server, err = (&websocket.Upgrader{}).Upgrade(writer, request, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := <-dialed; err != nil {
		t.Fatal(err)
	}
	return pair
}

func TestGatewayForwardingProxyPreservesBytesAndTrace(t *testing.T) {
	policy, _ := newCodexInboundPolicyForTest(t)
	monitor := newRelayMonitor().startGatewayConnection("test", "test", "ws://gateway.test", 0)
	upstream, downstream := newGatewayPipePair(t), newGatewayPipePair(t)
	logs := captureStdLog(t)

	request := mustValidateClientFrame(t, policy, `{"id":"list-private","method":"thread/list","params":{"limit":1}}`)
	monitor.beginRPCRequest(request, len(request))
	done := make(chan string, 1)
	go func() {
		done <- copyWebSocketFrames(context.Background(), upstream.server, downstream.server, &sync.Mutex{}, &sync.Mutex{}, policy, monitor)
	}()
	// 先发未授权通知，下一帧必须直接读到获准的原文。
	if err := upstream.client.SetWriteDeadline(time.Now().Add(benchWSReadTimeout)); err != nil {
		t.Fatal(err)
	}
	if err := upstream.client.WriteMessage(websocket.TextMessage, []byte(`{"method":"item/agentMessage/delta","params":{"threadId":"denied"}}`)); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		kind int
		data string
	}{
		{websocket.TextMessage, ` { "method":"item/agentMessage/delta", "params":{"threadId":"allowed","delta":"中\u6587","n":9007199254740993} } `},
		{websocket.BinaryMessage, `{"method":"turn/started","params":{"threadId":"denied"}}`},
		{websocket.TextMessage, `{"method":"turn/started","params":{},"method":false}`},
		{websocket.TextMessage, `{"id":"list-private","error":{"code":-32000,"message":"private-body"}}`},
	} {
		if err := upstream.client.WriteMessage(tc.kind, []byte(tc.data)); err != nil {
			t.Fatal(err)
		}
		kind, got, err := readBenchWSMessage(downstream.client, benchWSReadTimeout)
		if err != nil || kind != tc.kind || string(got) != tc.data {
			t.Fatalf("unexpected frame kind=%d data=%q err=%v", kind, got, err)
		}
	}
	_ = upstream.client.Close()
	if reason := <-done; !strings.HasPrefix(reason, "upstream_read") {
		t.Fatalf("proxy exit = %q", reason)
	}
	for _, stage := range []string{"upstream_received", "response_policy", "client_written"} {
		if strings.Count(logs.String(), "stage="+stage) != 1 {
			t.Fatalf("missing or repeated %s trace: %s", stage, logs.String())
		}
	}
	if strings.Contains(logs.String(), "list-private") || strings.Contains(logs.String(), "private-body") {
		t.Fatal("session list trace exposed the RPC ID or message")
	}
	stats := monitor.parent.snapshot().AppServerGateway
	if stats.RPC.OutstandingRequests != 0 || stats.RPC.Responses != 1 ||
		stats.UpstreamToClient.DroppedFrames != 1 || stats.UpstreamToClient.ForwardedFrames != 4 {
		t.Fatalf("RPC=%+v upstream=%+v", stats.RPC, stats.UpstreamToClient)
	}
}

func TestGatewayForwardingBrokerTracksDeliveredFrame(t *testing.T) {
	policy, _ := newCodexInboundPolicyForTest(t)
	pair := newGatewayPipePair(t)
	monitor := newRelayMonitor().startGatewayConnection("test", "test", "ws://gateway.test", 0)
	b := &codexGatewayBroker{
		router: policy.router, policy: policy, sink: newCodexGatewaySink(pair.server, &sync.Mutex{}, monitor),
		pending: map[string][]byte{}, pendingDelivered: map[string]*codexGatewaySink{},
	}
	send := func(input, want string) {
		t.Helper()
		received := startBenchWSReadOne(pair.client, benchWSReadTimeout)
		if b.handleUpstreamFrame(websocket.TextMessage, []byte(input)) {
			t.Fatal("broker stopped")
		}
		if got := <-received; got.err != nil || string(got.data) != want {
			t.Fatalf("got %q err=%v want %q", got.data, got.err, want)
		}
	}
	first := []byte(`{"id":"old","method":"initialize","params":{}}`)
	second := []byte(`{"id":"new","method":"initialize","params":{}}`)
	b.interceptClientFrame(first)
	b.interceptClientFrame(second)
	id := json.RawMessage(`"old"`)
	policy.rememberPendingClientRequest(&id, "initialize", nil)
	monitor.beginRPCRequest(second, len(second))
	send(`{"id":"old","result":{"ok":true}}`, `{"id":"new","result":{"ok":true}}`)
	if got := monitor.parent.snapshot().AppServerGateway.RPC; got.Responses != 1 || got.OutstandingRequests != 0 {
		t.Fatalf("same-length ID rewrite did not complete the replacement RPC: %+v", got)
	}
	const delta = ` {"params":{"threadId":"allowed","delta":"\u0061","turnId":"turn"},"method":"item/agentMessage/delta"} `
	const invalid = `{"method":"turn/started","params":{"threadId":"allowed","turnId":"turn"},"method":1}`
	send(delta, delta)
	send(invalid, invalid)
	if len(b.activeTurns) != 0 {
		t.Fatal("delta or invalid frame started a turn")
	}
	const started = `{"method":"turn/started","params":{"thread_id":"allowed","turn":{"id":"turn"}}}`
	send(started, started)
	if _, ok := b.activeTurns[brokerTurnKey{threadID: "allowed", turnID: "turn"}]; !ok {
		t.Fatal("nested turn ID was lost")
	}
	const approval = ` {"id":7,"method":"execCommandApproval","params":{"threadId":"allowed","turnId":"turn","callId":"test"}} `
	send(approval, approval)
	if string(b.pending["7"]) != approval || b.pendingDelivered["7"] != b.sink {
		t.Fatal("approval replay must retain the original bytes and current sink")
	}
}

func TestGatewayForwardingLargeResponseMatchesJSON(t *testing.T) {
	padding := strings.Repeat(" ", appServerHistoryInlinePageBytes)
	for _, body := range []string{
		`{"id":9007199254740993,"result":null,"error":null}`,
		`{"jsonrpc":"2.0","id":5,"id":"5","result":{"n":1e999},"result":{},"error":{"code":-1}}`,
		`{"id":42,"result":{},"Result":null,"Error":null}`,
		`{"id":null,"result":{}}`,
		`{"id":5,"result":{},"method":"one","method":null}`,
		`{"id":5,"result":{},"method":true}`,
		`{"id":5,"res\u0075lt":{"nested":{"result":{}}}}`,
		`{"id":5,"result":{}} trailing`,
	} {
		raw := []byte(body + padding)
		var want appServerGatewayFrame
		err := json.Unmarshal(raw, &want)
		got := decodeGatewayUpstreamFrame(raw)
		if (err != nil && got.rpc != nil) || (err == nil && !reflect.DeepEqual(got.rpc, &want)) {
			t.Fatalf("gateway and encoding/json disagree on %s", body)
		}
	}
}

func TestGatewayForwardingQueuedReplyNullAndError(t *testing.T) {
	b := &codexGatewayBroker{}
	trackQueueForTest(t, b, 1, "first")
	trackQueueForTest(t, b, 2, "second")
	withResult := []byte(`{"id":1,"result":null,"error":{"code":-1,"message":"ambiguous"}}`)
	rejected := []byte(`{"id":2,"error":{"code":-1,"message":"rejected"}}`)
	if b.observeQueuedResponse(websocket.TextMessage, withResult) || b.observeQueuedResponse(websocket.BinaryMessage, rejected) ||
		!b.observeQueuedResponse(websocket.TextMessage, rejected) || len(b.queuedTurns) != 1 || len(b.queuedAttempts) != 0 {
		t.Fatal("only a text error without a result key should reject a queued attempt")
	}
}

func TestGatewayForwardingHistoryMixedPage(t *testing.T) {
	router := &Router{historyMedia: newAppServerHistoryMediaStore(), historyOutput: newAppServerHistoryOutputStore()}
	const image = "data:image/png;base64,AQID"
	const number = "9007199254740993"
	raw := []byte(`{"id":` + number + `,"result":{"data":[{"items":[{"type":"mcpToolCall","result":{` +
		`"text":"` + strings.Repeat("a", appServerHistoryInlinePageBytes) + `","n":` + number +
		`,"screenshot":{"url":"` + image + `"}}}]}]}}`)
	redacted, changed := router.redactInlineHistoryImagesInGatewayResponse(raw)
	if !changed || bytes.Contains(redacted, []byte(image)) {
		t.Fatal("expected image redaction")
	}
	if got := router.rewriteHistoryResponse(raw, true); !bytes.Equal(got, redacted) || len(router.historyOutput.entries) != 0 {
		t.Fatal("redact-only response externalized tool output")
	}
	expected, changed := router.dehydrateHistoryOutputs(redacted, appServerHistoryInlineOutputBytes)
	if !changed || !bytes.Equal(router.rewriteHistoryResponse(raw, false), expected) {
		t.Fatal("combined rewrite differs from the two-step result")
	}
	if len(router.historyOutput.entries) != 1 {
		t.Fatal("expected a single deduplicated output")
	}
	for _, entry := range router.historyOutput.entries {
		if bytes.Contains(entry.data, []byte(image)) || !bytes.Contains(entry.data, []byte(appServerHistoryMediaURLPrefix)) ||
			!bytes.Contains(entry.data, []byte(number)) {
			t.Fatal("externalized output lost precision or retained the inline screenshot")
		}
	}

	// 图片移除后页长不足 64 KiB，即使原页很大也应保留工具正文。
	body := strings.Repeat("x", appServerHistoryInlineOutputBytes+1)
	page := []byte(`{"result":[{"type":"image","url":"data:image/png;base64,` + strings.Repeat("AQID", 20000) +
		`"},{"type":"commandExecution","aggregatedOutput":"` + body + `"}]}`)
	got := router.rewriteHistoryResponse(page, false)
	if !bytes.Contains(got, []byte(body)) || !bytes.Contains(got, []byte(appServerHistoryMediaURLPrefix)) || len(got) > appServerHistoryInlinePageBytes {
		t.Fatal("output threshold must use the redacted page length")
	}
}

func TestGatewayForwardingHistoryEscapedSubagent(t *testing.T) {
	raw := json.RawMessage(`{"data":[{"items":[{"type":"sub\u0041gentActivity","kind":"started","agentThreadId":"child"}]}]}`)
	pending := appServerGatewayPendingThreadRequest{method: "thread/turns/list", threadID: "allowed"}
	codex, _ := newCodexInboundPolicyForTest(t)
	if got := codex.relatedThreadsFromResult(raw, pending); len(got) != 1 || got[0].id != "child" || !got[0].readOnly {
		t.Fatalf("escaped subagent should remain read-only: %+v", got)
	}
	claude, _ := newClaudeInboundPolicyForTest(t)
	if got := claude.relatedThreadsFromResult(raw, pending); len(got) != 0 {
		t.Fatal("Claude tool invocation IDs must not grant thread access")
	}
}
