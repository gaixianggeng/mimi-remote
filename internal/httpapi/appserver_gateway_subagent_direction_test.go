package httpapi

import (
	"encoding/json"
	"fmt"
	"testing"

	"github.com/gorilla/websocket"
)

func TestGatewaySubagentReplyPreservesMainThreadInputAcrossConnections(t *testing.T) {
	const reply = `{"id":"reply","type":"subAgentActivity","kind":"interacted","agentThreadId":"allowed","agentPath":"/root"}`
	for _, method := range []string{"item/started", "item/completed", "turn/completed", "thread/read", "thread/turns/list", "thread/items/list"} {
		t.Run(method, func(t *testing.T) {
			phone, dir := newCodexInboundPolicyForTest(t)
			pad := newAppServerGatewayPolicy(phone.router, "codex")
			observe := func(p *appServerGatewayPolicy, frame string) []byte {
				t.Helper()
				data, ok, err := p.observeUpstreamFrame(websocket.TextMessage, []byte(frame))
				if err != nil || !ok {
					t.Fatalf("frame not forwarded: %v", err)
				}
				return data
			}
			response := func(p *appServerGatewayPolicy, method, thread, result string) []byte {
				t.Helper()
				id := json.RawMessage("42")
				err := p.rememberPendingThreadRequest(&id, appServerGatewayPendingThreadRequest{
					method: method, threadID: thread, itemsTurnID: "t", appServerOnly: true,
				})
				if err != nil {
					t.Fatal(err)
				}
				return observe(p, `{"id":42,"result":`+result+`}`)
			}
			check := func(p *appServerGatewayPolicy, id string, wantReadOnly bool) {
				t.Helper()
				raw := response(p, "thread/read", id, fmt.Sprintf(
					`{"thread":{"id":%q,"cwd":%q,"status":{"type":"active"},"canAcceptDirectInput":true}}`, id, dir))
				var result struct {
					Result struct {
						Thread struct {
							CanAcceptDirectInput *bool
							MimiRemote           struct{ ReadOnly bool }
						}
					}
				}
				if err := json.Unmarshal(raw, &result); err != nil {
					t.Fatal(err)
				}
				thread := result.Result.Thread
				record, ok := p.allowedThread(id)
				if !ok || thread.CanAcceptDirectInput == nil || *thread.CanAcceptDirectInput == wantReadOnly ||
					thread.MimiRemote.ReadOnly != wantReadOnly || record.readOnlySubagent != wantReadOnly ||
					gatewayThreadRejectsWrites(record) != wantReadOnly {
					t.Errorf("%s: want readOnly=%t, got readOnly=%t, subagent=%t", id, wantReadOnly, thread.MimiRemote.ReadOnly, record.readOnlySubagent)
				}
			}
			check(phone, "allowed", false)
			check(pad, "allowed", false)
			observe(phone, `{"method":"item/completed","params":{"threadId":"allowed","item":{"type":"subAgentActivity","kind":"started","agentThreadId":"worker"}}}`)
			check(phone, "worker", true)
			switch method {
			case "item/started", "item/completed":
				observe(phone, `{"method":"`+method+`","params":{"threadId":"worker","item":`+reply+`}}`)
			case "turn/completed":
				observe(phone, `{"method":"turn/completed","params":{"threadId":"worker","turn":{"id":"t","items":[`+reply+`]}}}`)
			case "thread/read":
				response(phone, method, "worker", fmt.Sprintf(`{"thread":{"id":"worker","cwd":%q,"parentThreadId":"allowed","turns":[{"id":"t","items":[%s]}]}}`, dir, reply))
			case "thread/turns/list":
				response(phone, method, "worker", `{"data":[{"id":"t","items":[`+reply+`]}],"nextCursor":null}`)
			case "thread/items/list":
				response(phone, method, "worker", `{"data":[
					{"turnId":"t","item":`+reply+`},
					{"turnId":"t","item":{"id":"spawn","type":"subAgentActivity","kind":"started","agentThreadId":"nested"}}
				],"nextCursor":null}`)
				check(phone, "nested", true)
			}
			for _, p := range []*appServerGatewayPolicy{phone, pad, newAppServerGatewayPolicy(phone.router, "codex")} {
				check(p, "allowed", false)
				check(p, "worker", true)
				for _, id := range []string{"allowed", "worker"} {
					frame := fmt.Sprintf(`{"id":43,"method":"turn/steer","params":{"threadId":%q,"expectedTurnId":"active","input":[{"type":"text","text":"update"}]}}`, id)
					_, err := p.validateClientFrame(websocket.TextMessage, []byte(frame))
					if (err == nil) != (id == "allowed") {
						t.Errorf("unexpected steer authorization for %s: %v", id, err)
					}
				}
			}
		})
	}
}

func TestGatewaySubagentContactDoesNotGrantRelatedAccess(t *testing.T) {
	for _, field := range []string{`"interacted"`, `"unknown"`, `""`, `null`, `42`, `"sendInput"`, `"sendMessage"`, `"wait"`, `"resumeAgent"`, `"followupTask"`} {
		t.Run(field, func(t *testing.T) {
			p, _ := newCodexInboundPolicyForTest(t)
			p.allowRelatedThreadsFromNotification("turn/completed", json.RawMessage(fmt.Sprintf(`{"threadId":"allowed","turn":{"items":[
				{"type":"subAgentActivity","kind":%s,"agentThreadId":"peer"},
				{"type":"collabAgentToolCall","tool":%s,"senderThreadId":"allowed","receiverThreadIds":["other"]},
				{"type":"subAgentActivity","kind":"completed","agentThreadId":"root","agentPath":"/root"},
				{"type":"collabAgentToolCall","tool":"spawnAgent","receiverThreadIds":["real"]}
			]}}`, field, field)))
			for _, id := range []string{"peer", "other", "root"} {
				if _, ok := p.allowedThread(id); ok {
					t.Errorf("contact granted access to %s", id)
				}
			}
			if real, ok := p.allowedThread("real"); !ok || !real.readOnlySubagent {
				t.Fatal("spawned worker must remain read-only")
			}
		})
	}
}
