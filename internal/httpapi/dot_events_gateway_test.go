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
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// This probe never starts an installed agent or a model. Only the upstream is
// replaced: both directions pass through the normal Mimi WebSocket gateway.
const dotQuestion = "MimiEvent1548：在当前已选中的 Mac 上委派一个独立的本地 Codex 只读任务，标题 MimiEvent1548。仅心算 37 乘 43，只回复大写 CHECK 加短横线和结果。不要读写文件、执行命令、联网或调用工具。"

var dotLocalPort = flag.Int("dot-loopback", 0, "opt in to the local MCP test, pin callback to this loopback port")
var dotPrivate = flag.Bool("dot-private", false, "opt in to a single private synthetic MCP subscription")

func dotRoundTrip(t *testing.T, exchange func(string) string) {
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
	send(fmt.Sprintf(`{"id":2,"method":"turn/start","params":{"threadId":"thread-1","cwd":%q,
		"input":[{"type":"text","text":%q}],"approvalPolicy":"on-request","approvalsReviewer":"user",
		"sandboxPolicy":{"type":"readOnly","networkAccess":false}}}`, dir, dotQuestion))
	var request struct {
		Method string
		Params struct {
			ThreadID string
			Input    []struct{ Type, Text string }
		}
	}
	if json.Unmarshal(next(), &request) != nil || request.Method != "turn/start" ||
		request.Params.ThreadID != "thread-1" || len(request.Params.Input) != 1 ||
		request.Params.Input[0].Type != "text" || request.Params.Input[0].Text != dotQuestion {
		t.Fatal("unexpected gateway input")
	}
	up.emit(t, backend, `{"id":2,"result":{"turn":{"id":"turn-1","status":"inProgress","items":[]}}}`)
	up.emit(t, backend, brokerTurnStartedFrame)
	readFrameWithMethod(t, client, "turn/started", 3*time.Second)
	t.Log("Mimi gateway delivered synthetic turn to probe")
	answer := exchange(request.Params.Input[0].Text)
	// The upstream owns the destination. No tool accepts an arbitrary thread or turn.
	up.emit(t, backend, fmt.Sprintf(`{"method":"item/completed","params":{"threadId":"thread-1","turnId":"turn-1",
		"item":{"type":"agentMessage","phase":"final_answer","id":"answer-1","text":%q}}}`, answer))
	up.emit(t, backend, brokerTurnDoneFrame)
	raw := readFrameWithMethod(t, client, "item/completed", 3*time.Second)
	var item struct {
		Params struct {
			ThreadID, TurnID string
			Item             struct{ Type, Text string }
		}
	}
	if json.Unmarshal(raw, &item) != nil || item.Params.ThreadID != request.Params.ThreadID ||
		item.Params.TurnID != "turn-1" || item.Params.Item.Type != "agentMessage" || item.Params.Item.Text != answer {
		t.Fatal("response did not reach the originating turn")
	}
	readFrameWithMethod(t, client, "turn/completed", 3*time.Second)
	if answer != "CHECK-1591" {
		t.Fatal("unexpected answer received in original thread")
	}
	t.Log("original Mimi turn received CHECK-1591")
}

// TestDotEventsProbe is opt-in. A private run listens only on an owner-private
// Unix socket. The normal test suite never starts a cloud connection.
func TestDotEventsProbe(t *testing.T) {
	if !*dotPrivate && *dotLocalPort == 0 {
		t.Skip("manual, one-message subscription probe")
	}
	if *dotPrivate && *dotLocalPort != 0 || *dotLocalPort < 0 || *dotLocalPort > 65535 ||
		*dotProxyPort < 0 || *dotProxyPort > 65535 || !*dotPrivate && *dotProxyPort != 0 {
		t.Fatal("choose only one callback mode")
	}
	lab := &dotLab{port: *dotLocalPort, ready: make(chan struct{}), reply: make(chan string, 1)}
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
	dotRoundTrip(t, func(text string) string {
		status := lab.publish(text)
		fmt.Println("one webhook HTTP status", status)
		if status < 200 || status >= 300 {
			t.Fatal("delivery not acknowledged")
		}
		select {
		case answer := <-lab.reply:
			return answer
		case <-time.After(9 * time.Minute):
			t.Fatal("no tool reply")
		}
		return ""
	})
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := srv.Shutdown(ctx); err != nil {
		t.Fatal("reply transport did not finish")
	}
}
