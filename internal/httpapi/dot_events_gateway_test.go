package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// This probe never starts an installed agent or a model. Only the upstream is
// replaced: both directions pass through the normal Mimi WebSocket gateway.
const dotQuestion = "MimiEvent1548：在当前已选中的 Mac 上委派一个独立的本地 Codex 只读任务，标题 MimiEvent1548。仅心算 37 乘 43，只回复大写 CHECK 加短横线和结果。不要读写文件、执行命令、联网或调用工具。"

var dotLocalPort = flag.Int("dot-loopback", 0, "opt in to the local MCP test, pin callback to this loopback port")
var dotPrivate = flag.Bool("dot-private", false, "opt in to a single private synthetic MCP subscription")

type dotSample struct{ question, want string }

func dotRoundTrip(t *testing.T, exchange func(string) string) {
	t.Helper()
	dotConversation(t, []dotSample{{dotQuestion, "CHECK-1591"}}, exchange)
}

func dotConversation(t *testing.T, samples []dotSample, exchange func(string) string) {
	t.Helper()
	dotConversationWithCheck(t, samples, exchange, dotFlow{})
}

type dotFlow struct {
	assess     func(int, string) bool
	beforeSend func(int)
	alerts     *dotAlerts
}

func dotConversationWithCheck(t *testing.T, samples []dotSample, exchange func(string) string, flow dotFlow) {
	t.Helper()
	up := newBrokerUpstream(t)
	handler, dir := appServerGatewayRouterFixture(t, up.url)
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	client := brokerDial(t, server, "")
	backend := up.accept(t)
	next := func() []byte {
		t.Helper()
		select {
		case raw := <-up.frames:
			return raw
		case <-time.After(4 * time.Second):
			t.Fatal("missing request at test upstream")
			return nil
		}
	}
	send := func(frame string) {
		t.Helper()
		if err := client.WriteMessage(websocket.TextMessage, []byte(frame)); err != nil {
			t.Fatal("gateway input failed")
		}
	}
	send(`{"id":1,"method":"thread/list","params":{}}`)
	respondToThreadListAuthorization(t, backend, next(), dir, "thread-1")
	if !bytes.Contains(readGatewayRaw(t, client), []byte("thread-1")) {
		t.Fatal("missing test thread")
	}
	// Continuously drain the same socket to respond to pings during cloud runs.
	if err := client.SetReadDeadline(time.Time{}); err != nil {
		t.Fatal("failed to clear discovery deadline")
	}
	frames := make(chan []byte, 32)
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		defer close(frames)
		for {
			_, frame, err := client.ReadMessage()
			if err != nil {
				return
			}
			select {
			case frames <- frame:
			case <-stop:
				return
			}
		}
	}()
	receive := func() []byte {
		t.Helper()
		select {
		case raw, ok := <-frames:
			if !ok {
				t.Fatal("original socket closed")
			}
			return raw
		case <-time.After(4 * time.Second):
			t.Fatal("response missing on original socket")
		}
		return nil
	}
	for index, sample := range samples {
		n := index + 1
		if flow.beforeSend != nil {
			flow.beforeSend(n)
		}
		turn := fmt.Sprintf("turn-%d", n)
		item := fmt.Sprintf("answer-%d", n)
		send(fmt.Sprintf(`{"id":%d,"method":"turn/start","params":{"threadId":"thread-1","cwd":%q,
            "input":[{"type":"text","text":%q}],"approvalPolicy":"on-request","approvalsReviewer":"user",
            "sandboxPolicy":{"type":"readOnly","networkAccess":false}}}`, n+1, dir, sample.question))
		var req struct {
			ID     int
			Method string
			Params struct {
				ThreadID string
				Input    []struct{ Type, Text string }
			}
		}
		if json.Unmarshal(next(), &req) != nil || req.ID != n+1 || req.Method != "turn/start" ||
			req.Params.ThreadID != "thread-1" || len(req.Params.Input) != 1 ||
			req.Params.Input[0].Type != "text" || req.Params.Input[0].Text != sample.question {
			t.Fatal("unexpected gateway input")
		}
		up.emit(t, backend, fmt.Sprintf(`{"id":%d,"result":{"turn":{"id":%q,"status":"inProgress","items":[]}}}`, req.ID, turn))
		up.emit(t, backend, strings.ReplaceAll(brokerTurnStartedFrame, "turn-1", turn))
		var response struct {
			ID     int
			Result struct{ Turn struct{ ID string } }
		}
		if json.Unmarshal(receive(), &response) != nil || response.ID != req.ID || response.Result.Turn.ID != turn {
			t.Fatal("unexpected turn acknowledgement")
		}
		expect := func(method string) dotGatewayFrame {
			t.Helper()
			var f dotGatewayFrame
			if json.Unmarshal(receive(), &f) != nil || f.Method != method || f.Params.ThreadID != req.Params.ThreadID || f.Params.TurnID != turn {
				t.Fatalf("wrong thread, turn or method for %s", method)
			}
			return f
		}
		expect("turn/started")
		t.Logf("round %d gateway delivered synthetic turn", n)
		answer := exchange(req.Params.Input[0].Text)
		deliver := func(answer string) {
			// Only this upstream knows the recipient. No tool accepts thread or turn IDs.
			up.emit(t, backend, fmt.Sprintf(`{"method":"item/completed","params":{"threadId":"thread-1","turnId":%q,
            "item":{"type":"agentMessage","phase":"final_answer","id":%q,"text":%q}}}`, turn, item, answer))
			up.emit(t, backend, strings.ReplaceAll(brokerTurnDoneFrame, "turn-1", turn))
			got := expect("item/completed").Params.Item
			if got.ID != item || got.Type != "agentMessage" || got.Text != answer {
				t.Fatal("reply did not reach its intended turn")
			}
			expect("turn/completed")
		}
		deliver(answer)
		matched := answer == sample.want
		if flow.assess != nil {
			matched = flow.assess(n, answer)
		}
		t.Logf("round %d original turn received reply, match=%t, unavailable=%t", n, matched, answer == "CHECK-0")
		if !matched {
			t.Errorf("round %d answer mismatch", n)
		}
		if flow.alerts != nil {
			flow.alerts.receive(t, func(seq int, text string) {
				turn = fmt.Sprintf("notice-turn-%d", seq)
				item = fmt.Sprintf("notice-item-%d", seq)
				up.emit(t, backend, strings.ReplaceAll(brokerTurnStartedFrame, "turn-1", turn))
				expect("turn/started")
				deliver(text)
			})
		}
	}
}

type dotGatewayFrame struct {
	Method string
	Params struct {
		ThreadID, TurnID string
		Item             struct{ ID, Type, Text string }
	}
}

// TestDotEventsProbe is opt-in. A private run listens only on an owner-private
// Unix socket. The normal test suite never starts a cloud connection.
func TestDotEventsProbe(t *testing.T) {
	if !*dotPrivate && *dotLocalPort == 0 {
		t.Skip("manual, synthetic subscription probe")
	}
	if *dotPrivate && *dotLocalPort != 0 || *dotLocalPort < 0 || *dotLocalPort > 65535 ||
		*dotProxyPort < 0 || *dotProxyPort > 65535 || !*dotPrivate && *dotProxyPort != 0 {
		t.Fatal("choose only one callback mode")
	}
	lab := &dotLab{port: *dotLocalPort, ready: make(chan struct{}), reply: make(chan string, 1)}
	samples := []dotSample{{dotQuestion, "CHECK-1591"}}
	if *dotActiveLabel != "" && !*dotDialog {
		t.Fatal("active task verification requires a dialog")
	}
	if *dotTitleLabel != "" {
		if *dotDialog {
			t.Fatal("choose either a single status lookup or a dialog")
		}
		samples = []dotSample{dotStatusSample(t, *dotTitleLabel)}
		lab.stopped = make(chan struct{})
	}
	if *dotDialog {
		if *dotActiveLabel != "" {
			samples = dotReadOnlySamples(t, *dotActiveLabel)
		} else {
			samples = dotDialogSamples(t)
		}
		lab.dialog = true
		lab.stopped = make(chan struct{})
	}
	var flow dotFlow
	if *dotNotify != "" {
		if *dotDialog || *dotTitleLabel != "" || *dotInbox != "" {
			t.Fatal("choose only one scenario")
		}
		samples = dotNotifySamples(t, *dotNotify)
		lab.stopped = make(chan struct{})
		lab.alerts = newDotAlerts(lab.stopped)
		flow.alerts = lab.alerts
	}
	if *dotInbox != "" {
		if *dotDialog || *dotTitleLabel != "" {
			t.Fatal("choose only one scenario")
		}
		samples, flow.assess = dotInboxTest(t, *dotInbox)
		// Do not include operator time in the third WebSocket round trip.
		flow.beforeSend = func(n int) {
			if n == 3 {
				dotWaitForChange(t)
			}
		}
		lab.natural = true
		lab.dialog = true
		lab.stopped = make(chan struct{})
	}
	srv := &http.Server{Handler: lab, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, WriteTimeout: 20 * time.Second}
	var listener net.Listener
	var err error
	if *dotPrivate {
		dir, errDir := os.MkdirTemp("", "dot-")
		if errDir != nil {
			t.Fatal("socket directory unavailable")
		}
		defer os.Remove(dir)
		listener, err = net.Listen("unix", filepath.Join(dir, "mcp.sock"))
	} else {
		listener, err = net.Listen("tcp", "127.0.0.1:0")
	}
	if err != nil {
		t.Fatal("listener unavailable")
	}
	go func() { _ = srv.Serve(listener) }()
	defer srv.Close()
	fmt.Println("probe listener", listener.Addr().String())
	select {
	case <-lab.ready:
	case <-time.After(20 * time.Minute):
		t.Fatal("no verified subscription")
	}
	// Allow the subscription response to reach the client before sending.
	time.Sleep(2 * time.Second)
	round := 0
	dotConversationWithCheck(t, samples, func(text string) string {
		round++
		status := lab.publish(text)
		fmt.Println("one webhook HTTP status", status)
		if status < 200 || status >= 300 {
			t.Fatal("delivery not acknowledged")
		}
		select {
		case answer := <-lab.reply:
			if *dotTitleLabel != "" || *dotActiveLabel != "" && round == 2 {
				t.Log("active observation", dotActiveObservation(samples[round-1].want, answer))
			}
			return answer
		case <-lab.stopped:
			select {
			case answer := <-lab.reply:
				return answer
			default:
				t.Fatal("unsubscribed without a reply")
			}
		case <-time.After(9 * time.Minute):
			t.Fatal("no tool reply")
		}
		return ""
	}, flow)
	if lab.stopped != nil {
		select {
		case <-lab.stopped:
			t.Log("subscription ended after dialog")
		case <-time.After(90 * time.Second):
			t.Log("no unsubscribe observed during grace period")
		}
	}
	// A proxy can preconnect while the final RPC drains. Allow the entire
	// header timeout for a connection with no request before declaring failure.
	ctx, cancel := context.WithTimeout(context.Background(), srv.ReadHeaderTimeout+5*time.Second)
	defer cancel()
	if err := srv.Shutdown(ctx); err != nil {
		t.Fatal("reply transport did not finish")
	}
}
