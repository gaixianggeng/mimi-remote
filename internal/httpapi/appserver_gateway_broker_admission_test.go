package httpapi

import (
	"context"
	"fmt"
	"net/http"
	"sync"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
	"github.com/gorilla/websocket"
)

func dialAdmissionUpstream(t *testing.T, up *brokerUpstream) *websocket.Conn {
	t.Helper()
	conn, _, err := websocket.DefaultDialer.Dial(up.url, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	return conn
}

func TestCodexGatewayBrokerConcurrentAdmissionDuringEviction(t *testing.T) {
	for _, secondKey := range []string{"other", "first"} {
		t.Run(secondKey, func(t *testing.T) {
			r := &Router{codexBrokers: map[string]*codexGatewayBroker{}}
			defer r.shutdownApprovalObservers()
			var upstreams []*brokerUpstream
			dial := func() *websocket.Conn {
				up := newBrokerUpstream(t)
				upstreams = append(upstreams, up)
				return dialAdmissionUpstream(t, up)
			}
			register := func(key string, conn *websocket.Conn, policy *appServerGatewayPolicy, sink *codexGatewaySink) *codexGatewayBroker {
				return r.registerCodexGatewayBroker(t.Context(), key, conn, policy, sink)
			}
			entered, proceed := make(chan struct{}), make(chan struct{})
			release := sync.OnceFunc(func() { close(proceed) })
			defer release()
			victim := &codexGatewayBroker{
				router: r, key: "offline", upstream: dial(), policy: newAppServerGatewayPolicy(r, "codex"),
				detachedAt: time.Now(),
				cancel: func() {
					close(entered)
					<-proceed
				},
			}
			r.codexBrokers[victim.key] = victim
			for i := 1; i < codexGatewayBrokerMax; i++ {
				key := fmt.Sprintf("online-%d", i)
				register(key, dial(), newAppServerGatewayPolicy(r, "codex"), newCodexGatewaySink(nil, nil, nil))
			}

			firstDial, secondDial := dial(), dial()
			firstSink, secondSink := newCodexGatewaySink(nil, nil, nil), newCodexGatewaySink(nil, nil, nil)
			firstResult := make(chan *codexGatewayBroker, 1)
			go func() {
				firstResult <- register("first", firstDial, newAppServerGatewayPolicy(r, "codex"), firstSink)
			}()
			select {
			case <-entered:
			case <-time.After(3 * time.Second):
				t.Fatal("eviction did not reach cleanup")
			}
			secondPolicy := newAppServerGatewayPolicy(r, "codex")
			secondResult := make(chan *codexGatewayBroker, 1)
			go func() { secondResult <- register(secondKey, secondDial, secondPolicy, secondSink) }()
			var second *codexGatewayBroker
			select {
			case second = <-secondResult:
			case <-time.After(3 * time.Second):
				t.Fatal("unrelated transport cleanup blocked broker admission")
			}
			release()
			first := <-firstResult
			if first == nil {
				t.Fatal("first connection lost its slot")
			}
			defer first.close("test_done")
			if second != nil {
				defer second.close("test_done")
			}
			r.codexBrokerMu.Lock()
			count, winner := len(r.codexBrokers), r.codexBrokers["first"]
			r.codexBrokerMu.Unlock()
			if count != codexGatewayBrokerMax || winner != first {
				t.Fatalf("registered %d brokers, winner %p, first %p", count, winner, first)
			}
			active := first.currentSink()
			if active == nil || firstSink.gen != 1 || first.policy.currentSinkGen == nil || first.policy.currentSinkGen() != active.gen {
				t.Fatal("registration must initialize the first sink generation and bind the policy to the current one")
			}
			if secondKey == "first" {
				if second != first || !first.acceptsClientFrame(secondSink) || !secondPolicy.isClosed() {
					t.Fatal("reconnect must take over the first broker and release its unused dial and policy")
				}
			} else {
				if second != nil || secondPolicy.isClosed() {
					t.Fatal("full registry must leave the new connection available for one-to-one forwarding")
				}
				if err := secondDial.WriteMessage(websocket.TextMessage, []byte("fallback")); err != nil {
					t.Fatal(err)
				}
				select {
				case <-upstreams[len(upstreams)-1].frames:
				case <-time.After(3 * time.Second):
					t.Fatal("fallback upstream did not receive the frame")
				}
				_ = secondDial.Close()
				secondPolicy.close()
			}
			r.shutdownApprovalObservers()
			for _, up := range upstreams {
				select {
				case <-up.closed:
				case <-time.After(3 * time.Second):
					t.Fatal("upstream still open after shutdown")
				}
			}
		})
	}
}

func TestCodexGatewayBrokerEvictionPreservesPendingTakeover(t *testing.T) {
	transitioning := &codexGatewayBroker{attachSeq: 1, detachedAt: time.Unix(1, 0)}
	idle := &codexGatewayBroker{detachedAt: time.Unix(2, 0)}
	if got := oldestDetachedCodexBroker(map[string]*codexGatewayBroker{"older": transitioning, "idle": idle}); got != idle {
		t.Fatalf("a reconnect waiting to install its sink must retain its slot, got %p want %p", got, idle)
	}
}

func TestCodexGatewayBrokerEvictionRechecksSelectedCandidate(t *testing.T) {
	r := &Router{codexBrokers: map[string]*codexGatewayBroker{}}
	defer r.shutdownApprovalObservers()
	up := newBrokerUpstream(t)
	victim := r.registerCodexGatewayBroker(t.Context(), "offline", dialAdmissionUpstream(t, up), newAppServerGatewayPolicy(r, "codex"), nil)
	for i := 1; i < codexGatewayBrokerMax; i++ {
		key := fmt.Sprintf("online-%d", i)
		r.registerCodexGatewayBroker(t.Context(), key, dialAdmissionUpstream(t, up), newAppServerGatewayPolicy(r, "codex"), newCodexGatewaySink(nil, nil, nil))
	}
	newSink := newCodexGatewaySink(nil, nil, nil)
	policy := newAppServerGatewayPolicy(r, "codex")
	defer policy.close()
	var selected *codexGatewayBroker
	var attached bool
	admitted := r.registerCodexGatewayBrokerWithEvictionHook(t.Context(), "new", dialAdmissionUpstream(t, up), policy, newCodexGatewaySink(nil, nil, nil), func(candidate *codexGatewayBroker) {
		selected = candidate
		attached = candidate.attach(newSink)
	})
	if selected != victim || !attached {
		t.Fatal("the selected offline broker must reconnect before the eligibility recheck")
	}
	if admitted != nil || waitForBroker(t, r, victim.key, true) != victim || !victim.acceptsClientFrame(newSink) {
		t.Fatal("the reconnected broker must retain its slot and active sink")
	}
}

func TestCodexGatewayBrokerEvictionPreservesReplacementApproval(t *testing.T) {
	up := newBrokerUpstream(t)
	replacementUp := newBrokerUpstream(t)
	provider := newFakePushProvider(t)
	server, r := pushTestFixture(t, up.url, provider.server.URL)
	const deviceID = "device-a"
	const requestID = `"approval-1"`
	registerPushDevice(t, server, deviceID)

	entered, proceed := make(chan struct{}), make(chan struct{})
	release := sync.OnceFunc(func() { close(proceed) })
	defer release()
	victim := &codexGatewayBroker{
		router: r, key: "offline", upstream: dialAdmissionUpstream(t, up), policy: newAppServerGatewayPolicy(r, "codex"),
		detachedAt: time.Unix(1, 0),
		cancel: func() {
			close(entered)
			<-proceed
		},
	}
	other := &codexGatewayBroker{
		router: r, key: "other-offline", upstream: dialAdmissionUpstream(t, up), policy: newAppServerGatewayPolicy(r, "codex"),
		detachedAt: time.Unix(2, 0),
	}
	r.codexBrokerMu.Lock()
	r.codexBrokers = map[string]*codexGatewayBroker{victim.key: victim, other.key: other}
	r.codexBrokerMu.Unlock()
	for i := 2; i < codexGatewayBrokerMax; i++ {
		key := fmt.Sprintf("online-%d", i)
		r.registerCodexGatewayBroker(t.Context(), key, dialAdmissionUpstream(t, up), newAppServerGatewayPolicy(r, "codex"), newCodexGatewaySink(nil, nil, nil))
	}
	oldAction, _, err := r.push.Actions().Issue(pushbridge.Action{
		Runtime: "codex", SessionKey: victim.key, RequestID: requestID, ThreadID: "thread-1", Kind: pushbridge.KindCommand,
	}, []string{deviceID})
	if err != nil {
		t.Fatal(err)
	}

	// 在 Begin 已放行后暂停旧决定，让同名 broker 在写回前登记相同 ID 的请求。
	oldDecisionStarted, resume := make(chan struct{}), make(chan struct{})
	resumeOldDecision := sync.OnceFunc(func() { close(resume) })
	defer resumeOldDecision()
	oldDecisionResult := make(chan error, 1)
	go func() {
		_, _, err := r.push.Decide(t.Context(), oldAction.ID, deviceID, pushbridge.DecisionAllow,
			func(ctx context.Context, action pushbridge.Action, decision pushbridge.Decision) error {
				close(oldDecisionStarted)
				<-resume
				return r.submitApprovalDecision(ctx, action, decision)
			},
		)
		oldDecisionResult <- err
	}()
	select {
	case <-oldDecisionStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("old decision did not enter the callback")
	}

	admit := func(up *brokerUpstream, key string, sink *codexGatewaySink) <-chan *codexGatewayBroker {
		conn := dialAdmissionUpstream(t, up)
		policy := newAppServerGatewayPolicy(r, "codex")
		result := make(chan *codexGatewayBroker, 1)
		go func() { result <- r.registerCodexGatewayBroker(t.Context(), key, conn, policy, sink) }()
		return result
	}
	first := admit(up, "new", newCodexGatewaySink(nil, nil, nil))
	select {
	case <-entered:
	case <-time.After(3 * time.Second):
		t.Fatal("the first eviction did not reach transport cleanup")
	}

	// 旧 broker 的传输清理尚未完成，同名重连回收第二个离线 broker 并签发新审批。
	replacementSink := newCodexGatewaySink(nil, nil, nil)
	var replacement *codexGatewayBroker
	select {
	case replacement = <-admit(replacementUp, victim.key, replacementSink):
	case <-time.After(3 * time.Second):
		t.Fatal("the old broker's cleanup blocked the replacement")
	}
	if replacement == nil || replacement == victim {
		t.Fatal("the same session must register a new broker")
	}
	replacement.observeLifecycle(websocket.TextMessage, []byte(brokerTurnStartedFrame))
	replacement.detach(replacementSink)
	replacement.handleUpstreamFrame(websocket.TextMessage, []byte(brokerApprovalFrame))
	notification := provider.waitFor(t, "approval.pending")
	actionID, _ := notification["action_id"].(string)

	// 旧上游已读到的迟到事件也不能按会话名撤销新审批。
	victim.observeLifecycle(websocket.TextMessage, []byte(brokerResolvedFrame))
	victim.observeLifecycle(websocket.TextMessage, []byte(brokerTurnDoneFrame))
	resumeOldDecision()
	select {
	case err := <-oldDecisionResult:
		if err == nil {
			t.Fatal("old decision must fail after eviction")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("old decision did not finish")
	}
	release()
	select {
	case got := <-first:
		if got == nil {
			t.Fatal("the first admission lost its slot")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("the first eviction did not finish")
	}
	if action, ok := r.push.Actions().Get(oldAction.ID); !ok || action.State != pushbridge.StateRevoked {
		t.Fatalf("old approval must be revoked, got %q", action.State)
	}
	if action, ok := r.push.Actions().Get(actionID); !ok || action.State != pushbridge.StatePending || action.RequestID != requestID {
		t.Fatalf("replacement approval must remain pending for request %s, got state %q and request %s", requestID, action.State, action.RequestID)
	}
	if status, body := postDecide(t, server, actionID, deviceID, "deny"); status != http.StatusOK || body["state"] != "rejected" {
		t.Fatalf("replacement decision failed: status=%d body=%v", status, body)
	}

	// 用新上游的读循环退出确认已收齐帧，再检查它只收到了新决定。
	replacement.close("test_done")
	select {
	case <-replacementUp.closed:
	case <-time.After(3 * time.Second):
		t.Fatal("replacement upstream did not close")
	}
	select {
	case frame := <-replacementUp.frames:
		if want := `{"id":` + requestID + `,"jsonrpc":"2.0","result":{"decision":"decline"}}`; string(frame) != want {
			t.Fatalf("replacement upstream received %s, want %s", frame, want)
		}
	default:
		t.Fatal("replacement upstream did not receive the new decision")
	}
	select {
	case frame := <-replacementUp.frames:
		t.Fatalf("replacement upstream received an extra frame: %s", frame)
	default:
	}
}
