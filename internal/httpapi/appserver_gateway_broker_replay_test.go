package httpapi

import (
	"fmt"
	"math/rand/v2"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestCodexGatewayBrokerReplayAcrossDecisionsAndTakeover(t *testing.T) {
	up := newBrokerUpstream(t)
	server, router := brokerTestServer(t, up.url, true)
	t.Cleanup(router.shutdownApprovalObservers)
	first := brokerDial(t, server, brokerTestSession)
	upstream := up.accept(t)

	// 逐帧比较。用下一条必达帧界定检查窗口，不能跳过意外的重复帧。
	expect := func(conn *websocket.Conn, frames ...string) {
		t.Helper()
		for _, frame := range frames {
			if got := string(readGatewayRaw(t, conn)); got != frame {
				t.Fatalf("received %s, want %s", got, frame)
			}
		}
	}
	reply := func(conn *websocket.Conn, id string) string {
		t.Helper()
		frame := `{"id":` + id + `,"result":{"decision":"denied"}}`
		if err := conn.WriteMessage(websocket.TextMessage, []byte(frame)); err != nil {
			t.Fatal(err)
		}
		return frame
	}

	const (
		number   = `{"id":7,"method":"execCommandApproval","params":{"threadId":"thread-1","turnId":"turn-1","callId":"numeric"}}`
		text     = `{"id":"7","method":"execCommandApproval","params":{"threadId":"thread-1","turnId":"turn-1","callId":"text"}}`
		resolved = `{"method":"serverRequest/resolved","params":{"threadId":"thread-1","requestId":7}}`
	)
	for _, frame := range []string{brokerTurnStartedFrame, number, brokerApprovalFrame, number, text} {
		up.emit(t, upstream, frame)
	}
	expect(first, brokerTurnStartedFrame, number, brokerApprovalFrame, text)

	// 客户端决定已送达，但上游还没发 resolved。接管必须按 policy 过滤缓存中间那条。
	decision := reply(first, `"approval-1"`)
	if got := string(readUpstreamFrame(t, up.frames)); got != decision {
		t.Fatalf("first decision = %s, want %s", got, decision)
	}
	second := brokerDial(t, server, brokerTestSession)
	expect(second, number, text)
	expectConnectionClosed(t, first, "同名会话接管后旧连接应结束")

	// 同一请求在重放后又实时到达。只有数字 7 已解决，字符串 "7" 仍可应答。
	up.emit(t, upstream, text)
	up.emit(t, upstream, resolved)
	expect(second, resolved)
	for _, id := range []string{`"approval-1"`, `7`} {
		reply(second, id)
		if got := string(readGatewayError(t, second).id); got != id {
			t.Fatalf("rejected decision id = %s, want %s", got, id)
		}
	}

	third := brokerDial(t, server, brokerTestSession)
	expect(third, text)
	decision = reply(third, `"7"`)
	if got := string(readUpstreamFrame(t, up.frames)); got != decision {
		t.Fatalf("unexpected or duplicate decision before final reply: %s", got)
	}
	up.emit(t, upstream, brokerTurnDoneFrame)
	expect(third, brokerTurnDoneFrame)
	if got := up.connections.Load(); got != 1 {
		t.Fatalf("reconnected to %d upstreams, want 1", got)
	}
}

// 同一条消息的三个提交中，一个被接收、一个被拒绝、一个写入失败。
// 任何排列下，从排队到 userMessage 开始再到完成，订阅都只应交接一次。
func TestCodexGatewayBrokerSeededQueueReplay(t *testing.T) {
	for _, seed := range []uint64{1, 7, 42, 476, 618, 639, 743, 800} {
		t.Run(fmt.Sprintf("seed_%d", seed), func(t *testing.T) {
			router := &Router{}
			enabled := true
			router.cfg.AppServer.ApprovalBroker = &enabled
			b := &codexGatewayBroker{router: router, policy: newAppServerGatewayPolicy(router, "codex")}
			t.Cleanup(b.policy.close)
			first := newCodexGatewaySink(nil, nil, nil)
			if !b.attach(first) {
				t.Fatal("initial attach failed")
			}
			trackQueueForTest(t, b, 1, "queued")
			trackQueueForTest(t, b, 2, "queued")
			rollback := trackQueueForTest(t, b, 3, "queued")

			steps := []string{"accepted", "rejected", "rollback", "started", "started", "previous-completed", "disconnect", "reconnect"}
			rng := rand.New(rand.NewPCG(seed, 0))
			rng.Shuffle(len(steps), func(i, j int) { steps[i], steps[j] = steps[j], steps[i] })
			t.Logf("seed=%d steps=%v", seed, steps)
			started := false
			attempts := 3
			latest := first
			for i, step := range steps {
				t.Logf("step %d: %s", i+1, step)
				switch step {
				case "accepted":
					attempts--
					b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":1,"result":{}}`))
				case "rejected":
					attempts--
					b.observeQueuedResponse(websocket.TextMessage, []byte(`{"id":2,"error":{"code":-1,"message":"rejected"}}`))
				case "rollback":
					attempts--
					rollback()
				case "started":
					b.observeLifecycle(websocket.TextMessage, []byte(`{"method":"item/started","params":{"threadId":"thread-1","turnId":"turn-2","item":{"type":"userMessage","clientId":"queued"}}}`))
					started = true
				case "previous-completed":
					b.observeLifecycle(websocket.TextMessage, []byte(brokerTurnDoneFrame))
				case "disconnect":
					// 若重连抢先到达，这就是迟到的旧 handler。
					b.detach(first)
					if latest == first {
						latest = nil
					}
				case "reconnect":
					latest = newCodexGatewaySink(nil, nil, nil)
					if !b.attach(latest) || latest.gen <= first.gen {
						t.Fatal("reconnect did not install a new sink generation")
					}
				}
				if b.acceptsClientFrame(first) != (latest == first) {
					t.Fatal("stale handler changed write ownership")
				}
				checkQueueReplay(t, b, latest, started, attempts)
			}

			b.detach(latest)
			b.observeLifecycle(websocket.TextMessage, []byte(`{"method":"turn/completed","params":{"threadId":"thread-1","turnId":"turn-2"}}`))
			if reason := b.sweepCloseReason(time.Now()); reason != "broker_idle_expired" {
				t.Fatalf("completed message left work behind: sweep=%q", reason)
			}
		})
	}
}

func checkQueueReplay(t *testing.T, b *codexGatewayBroker, latest *codexGatewaySink, started bool, attempts int) {
	t.Helper()
	b.mu.Lock()
	defer b.mu.Unlock()
	var wantGen uint64
	if latest != nil {
		wantGen = latest.gen
	}
	if b.sink != latest || b.activeSinkGen.Load() != wantGen {
		t.Fatalf("active sink generation = %d, want %d", b.activeSinkGen.Load(), wantGen)
	}
	if reason := b.sweepCloseReasonLocked(time.Now()); reason != "" {
		t.Fatalf("sweep retired pending work: %s", reason)
	}
	if got := len(b.queuedAttempts); got != attempts {
		t.Fatalf("in-flight attempts = %d, want %d", got, attempts)
	}
	_, queued := b.queuedTurns[brokerQueuedMessageKey{threadID: "thread-1", clientID: "queued"}]
	_, active := b.activeTurns[brokerTurnKey{threadID: "thread-1", turnID: "turn-2"}]
	holds := len(b.queuedTurns) + len(b.activeTurns)
	subscribed := b.threadNeedsSubscriptionLocked("thread-1")
	wantQueued := !started
	if holds != 1 || !subscribed || queued != wantQueued || active != started {
		t.Fatalf("queued=%t active=%t holds=%d subscribed=%t after started=%t", queued, active, holds, subscribed, started)
	}
}
