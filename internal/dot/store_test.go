package dot

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
)

func activeChat() (*Store, string) {
	s := NewStore()
	s.Subscribe("one", time.Now().Add(time.Hour))
	return s, s.Status().ConversationID
}

func TestStoreConcurrentRetries(t *testing.T) {
	s, id := activeChat()
	client := strings.ToUpper(uuid.NewString())
	var group sync.WaitGroup
	for range 24 {
		group.Go(func() {
			if _, err := s.Send(id, client, "test"); err != nil {
				t.Error(err)
			}
		})
	}
	group.Wait()
	if len(s.queue) != 1 || len(s.Snapshot().Messages) != 1 {
		t.Fatal("retry was enqueued twice")
	}
	if _, err := s.Send(id, client, "more"); err != errConflict {
		t.Fatal("changed body reused id")
	}
	d := <-s.queue
	if s.Reply(d.subID, d.ref, "", "bad") == nil {
		t.Fatal("unread write")
	}
	s.delivered(d, errors.New("timeout"))
	if s.Snapshot().Messages[0].Status != "unknown" {
		t.Fatal("failure should not claim delivery")
	}
	if msg, err := s.Read(d.subID, d.ref); err != nil || msg != "test" {
		t.Fatal("late read")
	}
	for range 10 {
		group.Go(func() {
			if err := s.Reply(d.subID, d.ref, "", "hello"); err != nil {
				t.Error(err)
			}
		})
	}
	group.Wait()
	if s.Reply(d.subID, d.ref, "update", "done") != nil || s.Reply(d.subID, d.ref, "update", "conflict") == nil {
		t.Fatal("conflicting update")
	}
	if s.Reply(d.subID, d.ref, "update", "done") != nil {
		t.Fatal("progress")
	}
	s.delivered(d, nil)
	_, _ = s.Read(d.subID, d.ref)
	got := s.Snapshot()
	if len(got.Messages) != 3 || got.Messages[0].Status != "replied" || got.Messages[2].InReplyTo != client || s.Status().LatestReplyID != got.Messages[2].ID {
		t.Fatal("bad order/association")
	}
}

func TestStoreRevocationAndRenewal(t *testing.T) {
	s, id := activeChat()
	now := time.Now()
	s.now = func() time.Time { return now }
	_, _ = s.Send(id, uuid.NewString(), "private")
	d := <-s.queue
	s.Subscribe("one", now.Add(time.Hour))
	if m, e := s.Read("one", d.ref); e != nil || m != "private" || s.Status().ConversationID != id {
		t.Fatal("renewal lost original")
	}
	now = now.Add(time.Hour)
	if s.Snapshot().State != "expired" || s.Reply("one", d.ref, "", "reply") == nil {
		t.Fatal("accepted expired tool")
	}
	if _, e := s.Send(id, uuid.NewString(), "lost"); e != errUnavailable {
		t.Fatal("accepted after expiration")
	}
	s.Subscribe("two", now.Add(time.Hour))
	if s.Status().ConversationID == id || len(s.Snapshot().Messages) != 0 {
		t.Fatal("new subscriber inherited chat")
	}
	if _, e := s.Send(id, uuid.NewString(), "stale draft"); e != errStale {
		t.Fatal("accepted stale draft")
	}
	for _, sub := range []string{"one", "two"} {
		if _, e := s.Read(sub, d.ref); e == nil || s.Reply(sub, d.ref, "late", "late") == nil {
			t.Fatal("stale ref")
		}
	}
	s.Unsubscribe("one")
	if s.Snapshot().State != "ready" {
		t.Fatal("old unsubscribe")
	}
	s.Unsubscribe("two")
	if s.Snapshot().State != "disconnected" {
		t.Fatal("still active")
	}
}

func TestStoreBoundedHistory(t *testing.T) {
	s, id := activeChat()
	first := strings.ToUpper(uuid.NewString())
	_, _ = s.Send(id, first, "first")
	d := <-s.queue
	for i := 0; i < historyLimit; i++ {
		if _, err := s.Send(id, uuid.NewString(), "item"); err != nil {
			t.Fatal(err)
		}
		<-s.queue
	}
	if _, e := s.Read(d.subID, d.ref); e != nil || len(s.Snapshot().Messages) != historyLimit {
		t.Fatal("screen history eviction discarded a live prompt")
	}
	for _, text := range []string{"received", "done", "failed", "question"} {
		for range 2 {
			if s.Reply(d.subID, d.ref, "", text) != nil {
				t.Fatal("late update")
			}
		}
	}
	messages := s.Snapshot().Messages
	for i, text := range []string{"received", "done", "failed", "question"} {
		m := messages[len(messages)-4+i]
		if m.Text != text || m.InReplyTo != first {
			t.Fatal("wrong update count or parent")
		}
	}
	for i := historyLimit; i < referenceLimit; i++ {
		if _, err := s.Send(id, uuid.NewString(), "item"); err != nil {
			t.Fatal(err)
		}
		<-s.queue
	}
	if _, e := s.Read(d.subID, d.ref); e == nil || len(s.refs) != referenceLimit {
		t.Fatal("reference limit")
	}
	if _, e := s.Send(id, first, "first"); e != errConflict {
		t.Fatal("evicted id replay")
	}
	for range queueLimit {
		_, _ = s.Send(id, uuid.NewString(), "queue")
	}
	if _, e := s.Send(id, uuid.NewString(), "full"); e != errBusy {
		t.Fatal("queue overflow")
	}
}

func TestOwnerRejectsAmbiguousInput(t *testing.T) {
	s, _ := activeChat()
	h := OwnerHandler(s)
	for _, body := range []string{`{}`, `{"clientId":3}`, `{"text":"a","text":"b"}`, `{"thread_id":"other"}`, `{"text":"a"}{}`, strings.Repeat("x", 1<<17)} {
		req := httptest.NewRequest("POST", "/api/dot/messages", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != 400 || len(s.queue) > 0 {
			t.Fatal("invalid request accepted")
		}
	}
}

func TestDotConversationThroughBothHandlers(t *testing.T) {
	// Simulate only the remote HTTPS transport. Process callbacks out of order.
	s := NewStore()
	b := New(s, 0)
	defer b.Close()
	args := mcpParams{Name: messageEvent, Arguments: map[string]string{"channel_id": privateChannel}}
	args.Delivery.Mode, args.Delivery.URL, args.Delivery.Secret = "webhook", "https://chatgpt.com/example", newWebhookSecret()
	seen := make(chan string, 2)
	b.clientFor = func(string, int) (*http.Client, error) {
		return &http.Client{Transport: mcpTransport(func(r *http.Request) (*http.Response, error) {
			body, _ := io.ReadAll(r.Body)
			var event struct {
				Challenge string
				Data      map[string]string
			}
			if json.Unmarshal(body, &event) != nil {
				return mcpResponse(400, "")
			}
			if event.Challenge != "" {
				return mcpResponse(200, string(body))
			}
			if len(event.Data) != 1 || bytes.Contains(body, []byte("private text")) {
				t.Error("exposed message")
			}
			seen <- event.Data["message_id"]
			return mcpResponse(202, "")
		})}, nil
	}
	bridgeRPC(t, b, "events/subscribe", args)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go s.dispatch(ctx, b.Deliver)
	owner := httptest.NewServer(OwnerHandler(s))
	defer owner.Close()
	for i := 0; i < 2; i++ {
		body, _ := json.Marshal(map[string]string{"clientId": uuid.NewString(), "conversationId": s.Status().ConversationID, "text": "private text"})
		res, err := http.Post(owner.URL+"/api/dot/messages", "application/json", bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != 202 {
			t.Fatal(res.StatusCode)
		}
	}
	ids := make([]string, 2)
	for i := range ids {
		select {
		case ids[i] = <-seen:
		case <-time.After(2 * time.Second):
			t.Fatal("missing event")
		}
	}
	tool := func(name string, args map[string]string) bool {
		return bridgeRPC(t, b, "tools/call", mcpParams{Name: name, Arguments: args})["isError"] == false
	}
	for _, i := range []int{1, 0} {
		if !tool("read_message", map[string]string{"message_id": ids[i]}) || !tool("reply", map[string]string{"message_id": ids[i], "text": "ok"}) {
			t.Fatal("read or reply failed")
		}
	}
	if tool("reply", map[string]string{"message_id": ids[0], "text": "bad", "target": "other"}) {
		t.Fatal("routing override")
	}
	if !tool("reply", map[string]string{"message_id": ids[0], "text": "late", "update_id": "done"}) {
		t.Fatal("follow up")
	}
	bridgeRPC(t, b, "events/unsubscribe", args)
	if tool("read_message", map[string]string{"message_id": ids[0]}) {
		t.Fatal("invalid reference survived")
	}
	res, err := http.Get(owner.URL + "/api/dot")
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	var snap Snapshot
	if json.NewDecoder(res.Body).Decode(&snap) != nil || len(snap.Messages) != 5 || snap.Messages[2].InReplyTo != snap.Messages[1].ID || snap.Messages[4].InReplyTo != snap.Messages[0].ID || snap.Messages[4].Text != "late" || snap.State != "disconnected" {
		t.Fatal("unexpected transcript")
	}
}

func TestStoreLongLivedSubscription(t *testing.T) {
	s, id := activeChat()
	for i := 0; i < retryLimit+2; i++ {
		if _, err := s.Send(id, uuid.NewString(), "test"); err != nil {
			t.Fatal(err)
		}
		<-s.queue
	}
	if len(s.clients) != retryLimit || len(s.refs) != referenceLimit {
		t.Fatal("unbounded retry history")
	}
}
