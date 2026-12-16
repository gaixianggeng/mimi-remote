package httpapi

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/harnessclient"
	"github.com/gorilla/websocket"
)

const memberAddressJSON = `{"kind":"subagent","parentSessionId":"p","childSessionId":"c","mode":"continuable"}`
const memberRequestJSON = `{"address":` + memberAddressJSON + `,"maxMessages":20,"memberCreatedAt":100}`
const memberRPCJSON = `{"rpcId":"read","method":"session/page","args":{"request":{"address":` + memberAddressJSON + `,"memberCreatedAt":100,"throughSeq":6,"beforeSeq":5,"maxMessages":20}}}`
const memberParentJSON = `{"kind":"sequenced","asOfSeq":100,"values":{"subagentCatalog":[{"id":"c","mode":"continuable","label":"worker","createdAt":100}]}}`
const memberChildJSON = `{"kind":"sequenced","asOfSeq":6,"values":{"subagent":{"mode":"continuable","label":"worker","seq":2},"title":"hidden"}}`

func memberSessions(dir string) []harnessclient.SessionSummary {
	return []harnessclient.SessionSummary{{SessionID: "p", CWD: dir}, {SessionID: "c", Origin: "subagent", ParentSessionID: "p", CWD: dir}}
}

func memberProjection(args map[string]any) json.RawMessage {
	if args["request"].(map[string]any)["sessionId"] == "p" {
		return json.RawMessage(memberParentJSON)
	}
	return json.RawMessage(strings.Replace(memberChildJSON, "asOfSeq\":6", "asOfSeq\":7", 1))
}

func memberEvent(seq int, text string) any {
	message := map[string]any{
		"role":   "assistant",
		"source": map[string]any{"kind": "model"},
		"content": []any{
			map[string]any{"type": "text", "text": text},
			map[string]any{"type": "reasoning", "text": "hidden"},
		},
	}
	return map[string]any{
		"type": "event",
		"event": map[string]any{
			"type": "assistant/message", "seq": seq, "surfaceOp": "append",
			"data": map[string]any{"message": message},
		},
	}
}

func TestHarnessNativeMemberOneShotStopsAtDescriptor(t *testing.T) {
	dir := t.TempDir()
	v := memberSnapshot(dir)
	v["records"] = v["records"].([]any)[:2]
	v["cursor"] = 2
	v["projections"] = json.RawMessage(`{"asOfSeq":2,"values":{"subagent":{"mode":"one-shot","seq":2}}}`)
	addr := harnessNativeReadAddress{Kind: "subagent", Parent: "p", Child: "c", Mode: "one-shot"}
	created := int64(100)
	if !addr.member(&created, 24) {
		t.Fatal("one-shot member rejected")
	}
	canonical, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	proof := memberProof{Address: addr, Created: created, Directory: canonical, Floor: 2}
	raw, _ := json.Marshal(v)
	clean, err := proof.window(raw, true, 0, 0)
	if err != nil || !strings.Contains(string(clean), `"records":[]`) || !strings.Contains(string(clean), `"hasMore":false`) {
		t.Fatalf("%s %v", clean, err)
	}
}

func TestHarnessNativeMemberSuppressesContextAndReplacements(t *testing.T) {
	for _, edit := range []func(map[string]any){
		func(e map[string]any) { e["type"] = "user/message" },
		func(e map[string]any) { e["surfaceOp"] = map[string]any{"op": "replace"} },
		func(e map[string]any) { e["sourceEventSeqs"] = []int{1} },
		func(e map[string]any) { e["data"] = map[string]any{"text": "hidden"} },
		func(e map[string]any) { e["data"].(map[string]any)["message"].(map[string]any)["source"] = nil },
	} {
		event := memberEvent(9, "hidden").(map[string]any)
		edit(event["event"].(map[string]any))
		var row memberRecord
		raw, _ := json.Marshal(event)
		if err := json.Unmarshal(raw, &row); err != nil {
			t.Fatal(err)
		}
		if v := fmt.Sprint(row.project()); strings.Contains(v, "hidden") {
			t.Fatal(v)
		}
	}
}

func memberSnapshot(dir string) map[string]any {
	return map[string]any{"type": "snapshot", "cursor": 6, "hasMore": true, "projections": json.RawMessage(memberChildJSON),
		"header":  map[string]any{"id": "c", "cwd": dir, "parentSession": "p", "origin": "subagent", "createdAt": 100},
		"records": []any{memberEvent(1, "hidden"), memberEvent(2, "hidden"), memberEvent(3, "visible"), memberEvent(4, "four"), memberEvent(5, "five"), memberEvent(6, "six")},
	}
}

type memberPageSpy struct {
	*harnessNativeSpy
	parent, child string
	page          map[string]any
	pages         int
	revoke        bool
}

func (s *memberPageSpy) CallRaw(_ context.Context, method string, args any) (json.RawMessage, error) {
	if method == "session/projections" {
		if args.(map[string]any)["request"].(map[string]any)["sessionId"] == "p" {
			return json.RawMessage(s.parent), nil
		}
		return json.RawMessage(s.child), nil
	}
	if method != harnessclient.MethodSessionPage {
		return nil, fmt.Errorf("unexpected method")
	}
	s.pages++
	if s.revoke {
		s.sessions = nil
	}
	forwarded, _ := json.Marshal(args)
	if strings.Contains(string(forwarded), "memberCreatedAt") || !strings.Contains(string(forwarded), memberAddressJSON) {
		return nil, fmt.Errorf("unexpected address")
	}
	return json.Marshal(s.page)
}

func TestHarnessNativeMemberPage(t *testing.T) {
	for _, tc := range []string{"allow", "wrong-parent", "wrong-dir", "missing-parent", "ambiguous", "blank", "wrong-mode", "mixed", "legacy", "stale", "no-catalog", "wrong-created", "wrong-label", "no-seq", "bad-cut", "bad-record", "revoke", "ordinary", "write", "projections"} {
		t.Run(tc, func(t *testing.T) {
			spy := &memberPageSpy{harnessNativeSpy: &harnessNativeSpy{}, parent: memberParentJSON, child: memberChildJSON}
			r, dir, outside := harnessNativeFixture(t, spy.harnessNativeSpy)
			r.harnessNativeUpstream = func(context.Context) (harnessNativeRPCUpstream, error) { return spy, nil }
			spy.sessions = memberSessions(dir)
			spy.page = memberSnapshot(dir)
			spy.page["records"] = spy.page["records"].([]any)[:4]
			body := memberRPCJSON
			switch tc {
			case "wrong-parent":
				spy.sessions[1].ParentSessionID = "other"
			case "wrong-dir":
				spy.sessions[1].CWD = outside
			case "missing-parent":
				spy.sessions = spy.sessions[1:]
			case "ambiguous":
				spy.sessions = append(spy.sessions, spy.sessions[0])
			case "blank":
				spy.sessions[1].Blank = true
			case "wrong-mode":
				body = strings.Replace(body, "continuable", "unknown", 1)
			case "mixed":
				body = strings.Replace(body, `"kind"`, `"sessionId":"p","kind"`, 1)
			case "legacy":
				spy.child = strings.Replace(spy.child, "sequenced", "migration-required", 1)
			case "stale":
				spy.child = strings.Replace(spy.child, `"asOfSeq":6`, `"asOfSeq":5`, 1)
			case "no-catalog":
				spy.parent = "{}"
			case "wrong-created":
				body = strings.Replace(body, "100", "101", 1)
			case "wrong-label":
				spy.child = strings.Replace(spy.child, "worker", "new", 1)
			case "no-seq":
				spy.child = strings.Replace(spy.child, `"seq":2`, `"seq":null`, 1)
			case "bad-cut":
				spy.page["cursor"] = 7
			case "bad-record":
				spy.page["records"] = []any{memberEvent(3, "hidden"), memberEvent(3, "hidden")}
			case "revoke":
				spy.revoke = true
			case "ordinary":
				body = `{"rpcId":"r","method":"session/page","args":{"request":{"address":{"kind":"session","sessionId":"c"},"throughSeq":6}}}`
			case "write":
				body = `{"rpcId":"r","method":"session/cancel","args":{"request":{"sessionId":"c"}}}`
			case "projections":
				body = `{"rpcId":"r","method":"session/projections","args":{"request":{"sessionId":"p"}}}`
			}
			rec := callHarnessNativeRPC(t, r, body, nil)
			reply := rec.Body.String()
			if strings.Contains(reply, "hidden") || strings.Contains(reply, dir) {
				t.Fatal(reply)
			}
			if tc == "allow" {
				env := decodeHarnessNativeEnvelope(t, rec)
				if !env.Result.OK || !strings.Contains(reply, "visible") || !strings.Contains(reply, `"hasMore":false`) || !strings.Contains(reply, `"memberFloor":2`) {
					t.Fatal(reply)
				}
			} else if rec.Code == http.StatusOK || strings.Contains(reply, "visible") || (spy.pages > 0 && tc != "bad-cut" && tc != "bad-record" && tc != "revoke") {
				t.Fatalf("unexpected %d (%d pages) %s", rec.Code, spy.pages, reply)
			}
		})
	}
}

func openMemberTest(t *testing.T, conn *websocket.Conn, request string) {
	sendHarnessNativeFrame(t, conn, map[string]any{"type": "open", "endpoint": "session/follow", "streamId": "leaf", "payload": map[string]any{"args": map[string]any{"request": json.RawMessage(request)}}})
}

func TestHarnessNativeMemberFollow(t *testing.T) {
	for _, tc := range []string{"revoke", "wrong-id", "wrong-header", "wrong-mode", "wrong-floor", "wrong-parent", "wrong-created", "lost-catalog", "legacy", "ordinary", "opt-in", "bad-carrier", "gap", "disconnect"} {
		t.Run(tc, func(t *testing.T) {
			stub := newHarnessNativeStreamStub(t)
			url, dir := harnessNativeStreamFixture(t, stub)
			stub.sessions = memberSessions(dir)
			stub.projection = func(args map[string]any) any {
				if tc == "lost-catalog" && len(stub.openedStreams()) > 0 {
					return nil
				}
				if tc == "legacy" {
					return nil
				}
				return memberProjection(args)
			}
			next := make(chan struct{})
			defer close(next)
			stub.muxOpen = func(conn *websocket.Conn, open map[string]any) {
				id := open["streamId"].(string)
				if open["endpoint"] == "$events" {
					h03SendUpstream(t, conn, id, map[string]any{"type": "ready", "clientId": "host"})
					return
				}
				raw, _ := json.Marshal(open)
				if strings.Contains(string(raw), "memberCreatedAt") || strings.Contains(string(raw), "assistantStream") || !strings.Contains(string(raw), "childSessionId") {
					t.Errorf("unexpected native request %s", raw)
				}
				v := memberSnapshot(dir)
				h := v["header"].(map[string]any)
				switch tc {
				case "wrong-id":
					h["id"] = "other"
				case "wrong-header":
					h["origin"] = "external"
				case "wrong-parent":
					h["parentSession"] = "other"
				case "wrong-mode":
					v["projections"] = json.RawMessage(strings.Replace(memberChildJSON, "continuable", "one-shot", 1))
				case "wrong-floor":
					v["projections"] = json.RawMessage(strings.Replace(memberChildJSON, `"seq":2`, `"seq":1`, 1))
				case "wrong-created":
					h["createdAt"] = 101
				case "bad-carrier":
					id = "other"
				}
				h03SendUpstream(t, conn, id, v)
				if tc == "disconnect" {
					return
				}
				if tc == "gap" {
					h03SendUpstream(t, conn, id, memberEvent(8, "hidden"))
					return
				}
				if tc != "revoke" {
					return
				}
				h03SendUpstream(t, conn, id, memberEvent(7, "live"))
				<-next
				h03SendUpstream(t, conn, id, memberEvent(8, "hidden"))
			}
			conn := dialHarnessNativeStream(t, url)
			req := memberRequestJSON
			if tc == "ordinary" {
				req = `{"address":{"kind":"session","sessionId":"c"}}`
			}
			if tc == "opt-in" {
				req = strings.Replace(req, `"maxMessages"`, `"assistantStream":true,"maxMessages"`, 1)
			}
			openMemberTest(t, conn, req)
			frame := readHarnessNativeFrame(t, conn)
			if tc == "revoke" || tc == "gap" || tc == "disconnect" {
				v := h03Value(t, frame)
				if v["hasMore"] != false || len(v["records"].([]any)) != 4 || strings.Contains(fmt.Sprint(v), "hidden") || !strings.Contains(fmt.Sprint(v), "visible") {
					t.Fatal(v)
				}
				if tc == "revoke" {
					live := h03Value(t, readHarnessNativeFrame(t, conn))
					if !strings.Contains(fmt.Sprint(live), "live") || strings.Contains(fmt.Sprint(live), "hidden") {
						t.Fatal(live)
					}
					stub.mu.Lock()
					stub.sessions = nil
					stub.mu.Unlock()
					next <- struct{}{}
				}
				frame = readHarnessNativeFrame(t, conn)
			}
			if frame["type"] != "error" || strings.Contains(fmt.Sprint(frame), "hidden") {
				t.Fatal(frame)
			}
			if tc == "ordinary" || tc == "opt-in" || tc == "legacy" {
				if n, _ := stub.upstreamTouches(); n != 0 {
					t.Fatal("unauthorized native open")
				}
			}
			h03Open(t, conn, "host", "$events", "")
			if v := h03Value(t, readHarnessNativeFrame(t, conn)); v["type"] != "ready" {
				t.Fatal(v)
			}
		})
	}
}

func TestHarnessNativeMemberPageDeadlineIncludesAuthentication(t *testing.T) {
	r, _, _ := harnessNativeFixture(t, &harnessNativeSpy{})
	var handshake context.Context
	r.harnessNativeUpstream = func(ctx context.Context) (harnessNativeRPCUpstream, error) {
		handshake = ctx
		return nil, memberDenied()
	}
	start := time.Now()
	rec := callHarnessNativeRPC(t, r, memberRPCJSON, nil)
	if rec.Code != http.StatusForbidden || handshake == nil {
		t.Fatal("member handshake was not attempted")
	}
	deadline, ok := handshake.Deadline()
	if !ok || deadline.Before(start.Add(memberReadTimeout)) || deadline.After(time.Now().Add(memberReadTimeout)) || handshake.Err() == nil {
		t.Fatal("member handshake is not covered by the page deadline")
	}
	handshake = nil
	callHarnessNativeRPC(t, r, `{"rpcId":"r","method":"session/list","args":{}}`, nil)
	if handshake == nil {
		t.Fatal("missing ordinary handshake")
	}
	if _, ok := handshake.Deadline(); ok {
		t.Fatal("ordinary session inherited member timeout")
	}
}

func TestHarnessNativeMemberSilentSnapshotUsesRemainingBudget(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		// An open carrier with no business frames must not extend the deadline.
		// The detached connection also exercises suppression of late errors.
		c := &harnessNativeStreamConn{}
		lease := &harnessNativeWSStream{
			memberDeadline: time.Now().Add(memberReadTimeout),
			upstream:       &harnessclient.Stream{},
		}
		time.Sleep(9 * time.Second)
		if c.openMemberSnapshot(t.Context(), nil, lease) {
			t.Fatal("silent member snapshot accepted")
		}
		if !time.Now().Equal(lease.memberDeadline) || t.Context().Err() != nil {
			t.Fatal("waiting for the snapshot reset the budget or cancelled the parent")
		}
	})
}

func TestHarnessNativeMemberBurstsBoundedAndOrdered(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		frames := make(chan harnessclient.StreamValue, 100)
		event := func(index int) harnessclient.StreamValue {
			return harnessclient.StreamValue{Raw: json.RawMessage(fmt.Sprint(index))}
		}
		start := time.Now()
		go func() {
			for i := 1; i <= 4; i++ {
				time.Sleep(time.Millisecond)
				frames <- event(i)
			}
		}()
		batch := collectMemberFrames(t.Context(), event(0), frames)
		if len(batch) != 5 || time.Since(start) != 8*time.Millisecond {
			t.Fatalf("burst size %d, wait %s", len(batch), time.Since(start))
		}
		for i := 0; i < 100; i++ {
			frames <- event(i)
		}
		close(frames)
		received, batches := 0, 0
		for first := range frames {
			group := collectMemberFrames(t.Context(), first, frames)
			if len(group) > 32 {
				t.Fatal("member authorization batch overflow")
			}
			batches++
			for _, value := range group {
				if string(value.Raw) != fmt.Sprint(received) {
					t.Fatal("member order changed")
				}
				received++
			}
		}
		if received != 100 || batches != 4 {
			t.Fatalf("got %d frames in %d batches", received, batches)
		}
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		if collectMemberFrames(ctx, event(100), nil) != nil {
			t.Fatal("retired lease retained events")
		}
	})
}
