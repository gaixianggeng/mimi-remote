package dot

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"
)

const testMessageID = "msg_0123456789abcdef0123456789abcdef"

type protocolStore struct {
	id, update, text string
	expires          time.Time
}

func (s *protocolStore) Subscribe(id string, expires time.Time) { s.id, s.expires = id, expires }
func (s *protocolStore) Unsubscribe(id string) {
	if s.id == id {
		s.id = ""
	}
}
func (s *protocolStore) Read(id, msg string) (string, error) {
	if s.id == "" || s.id != id || msg != testMessageID {
		return "", errors.New("private lookup failure")
	}
	return "owner text", nil
}
func (s *protocolStore) Reply(id, msg, update, text string) error {
	if _, err := s.Read(id, msg); err != nil {
		return err
	}
	s.update, s.text = update, text
	return nil
}

type mcpTransport func(*http.Request) (*http.Response, error)

func (f mcpTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func mcpResponse(code int, body string) (*http.Response, error) {
	return &http.Response{Header: http.Header{}, StatusCode: code, Body: io.NopCloser(strings.NewReader(body))}, nil
}

func bridgeFixture(t *testing.T, transport mcpTransport) (*Bridge, *protocolStore, mcpParams) {
	t.Helper()
	s := new(protocolStore)
	b := New(nil, 0)
	b.store = s
	b.clientFor = func(raw string, port int) (*http.Client, error) {
		client, err := webhookClient(raw, port)
		if err == nil {
			client.Transport = transport
		}
		return client, err
	}
	t.Cleanup(b.Close)
	p := mcpParams{Name: messageEvent, Arguments: map[string]string{"channel_id": privateChannel}}
	p.Delivery.Mode, p.Delivery.URL = "webhook", "https://chatgpt.com/receiver"
	p.Delivery.Secret = newWebhookSecret()
	return b, s, p
}

func newWebhookSecret() string {
	var key [32]byte
	rand.Read(key[:])
	return "whsec_" + base64.StdEncoding.EncodeToString(key[:])
}

func bridgeRPC(t *testing.T, b *Bridge, method string, params any) mcpFields {
	t.Helper()
	payload, _ := json.Marshal(mcpFields{"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
	w := httptest.NewRecorder()
	b.ServeHTTP(w, httptest.NewRequest("POST", "/mcp", bytes.NewReader(payload)))
	var reply struct{ Result mcpFields }
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &reply) != nil || reply.Result == nil {
		t.Fatalf("%s did not return a result", method)
	}
	return reply.Result
}

func TestDotBridgeLifecycle(t *testing.T) {
	var b *Bridge
	var p mcpParams
	var s *protocolStore
	var oldSecret string
	var first []byte
	calls, checks := 0, 0
	b, s, p = bridgeFixture(t, func(req *http.Request) (*http.Response, error) {
		raw, err := io.ReadAll(req.Body)
		if err != nil {
			t.Fatal("bad callback body")
		}
		id, when := req.Header.Get("webhook-id"), req.Header.Get("webhook-timestamp")
		sub := req.Header.Get("X-MCP-Subscription-Id")
		if sub == "" || when == "" || id == "" || req.Method != "POST" {
			t.Fatal("missing webhook metadata")
		}
		sign := func(secret string) string {
			key, _ := base64.StdEncoding.DecodeString(strings.TrimPrefix(secret, "whsec_"))
			h := hmac.New(sha256.New, key)
			h.Write([]byte(id + "." + when + "." + string(raw)))
			return "v1," + base64.StdEncoding.EncodeToString(h.Sum(nil))
		}
		var event struct {
			Type, Challenge, Name, EventID string
			Data                           map[string]string
		}
		if json.Unmarshal(raw, &event) != nil {
			t.Fatal("invalid callback body")
		}
		sig := sign(p.Delivery.Secret)
		if event.Type == "" && oldSecret != "" {
			sig += " " + sign(oldSecret)
		}
		if req.Header.Get("webhook-signature") != sig {
			t.Fatal("invalid signature")
		}
		if event.Type == "verification" && event.Challenge != "" {
			checks++
			echo, _ := json.Marshal(map[string]string{"challenge": event.Challenge})
			return mcpResponse(200, string(echo))
		}
		if sub != s.id || event.Name != messageEvent || event.EventID != id || len(event.Data) != 1 || event.Data["message_id"] != testMessageID || bytes.Contains(raw, []byte("owner text")) {
			t.Fatal("wrong event envelope")
		}
		calls++
		if calls == 1 {
			first = raw
			return mcpResponse(503, "")
		}
		if !bytes.Equal(first, raw) {
			t.Fatal("retries need to preserve the original ID and body")
		}
		// A synchronous tool call while the webhook is still open must not deadlock.
		read := bridgeRPC(t, b, "tools/call", mcpFields{"name": "read_message", "arguments": event.Data})
		if read["isError"] != false {
			t.Fatal("read failed")
		}
		return mcpResponse(202, "")
	})
	for _, method := range []string{"initialize", "tools/list", "events/list", "ping"} {
		bridgeRPC(t, b, method, mcpFields{"protocolVersion": "2025-06-18"})
	}
	firstID := bridgeRPC(t, b, "events/subscribe", p)["id"]
	if s.id == "" || s.id != firstID || time.Until(s.expires) > subscriptionTTL {
		t.Fatal("invalid subscription")
	}
	if bridgeRPC(t, b, "events/subscribe", p)["id"] != firstID || checks != 1 {
		t.Fatal("repeat subscription was not idempotent")
	}
	oldSecret = p.Delivery.Secret
	p.Delivery.Secret = newWebhookSecret()
	if bridgeRPC(t, b, "events/subscribe", p)["id"] != firstID || checks != 2 {
		t.Fatal("subscription rotation failed")
	}
	if b.Deliver(t.Context(), "other", testMessageID) == nil || calls != 0 {
		t.Fatal("stale delivery accepted")
	}
	if b.Deliver(t.Context(), s.id, testMessageID) != nil || calls != 2 {
		t.Fatal("event not delivered")
	}
	reply := func(args mcpFields) bool {
		return bridgeRPC(t, b, "tools/call", mcpFields{"name": "reply", "arguments": args})["isError"] == false
	}
	args := mcpFields{"message_id": testMessageID, "text": "first"}
	if !reply(args) || s.update != "" || s.text != "first" {
		t.Fatal("missing first reply")
	}
	args["update_id"], args["text"] = "check-2", "finished"
	if !reply(args) || s.update != "check-2" || s.text != "finished" {
		t.Fatal("missing follow-up")
	}
	for _, bad := range []mcpFields{
		{"message_id": testMessageID, "text": "hello", "recipient": "another"},
		{"message_id": testMessageID, "text": "hello", "update_id": ""},
		{"message_id": testMessageID, "text": strings.Repeat("字", 4001)},
		{"message_id": "other", "text": "hello"},
	} {
		if reply(bad) {
			t.Fatal("invalid tool input accepted")
		}
	}
	other := p
	other.Delivery.URL += "/other"
	for _, stop := range []bool{false, true} {
		if _, bad := b.subscription(t.Context(), stop, other); bad == nil || s.id != firstID {
			t.Fatal("new target displaced subscription")
		}
	}
	p.Delivery.Secret = ""
	for range 2 {
		bridgeRPC(t, b, "events/unsubscribe", p)
	}
	if s.id != "" || reply(args) || b.Deliver(t.Context(), firstID.(string), testMessageID) == nil {
		t.Fatal("revoked access still valid")
	}
	p.Delivery.Secret = newWebhookSecret()
	if bridgeRPC(t, b, "events/subscribe", p)["id"] == firstID {
		t.Fatal("subscription identity reused after revoke")
	}
}

func TestDotBridgeFailedVerificationAndExpiry(t *testing.T) {
	pass := false
	b, s, p := bridgeFixture(t, func(r *http.Request) (*http.Response, error) {
		raw, _ := io.ReadAll(r.Body)
		if !pass {
			return mcpResponse(200, `{"challenge":"wrong"}`)
		}
		return mcpResponse(200, string(raw))
	})
	if _, bad := b.subscription(t.Context(), false, p); bad == nil || bad["code"] != -32015 || s.id != "" {
		t.Fatal("wrong echo accepted")
	}
	pass = true
	ttl := int64(30000)
	p.TTL = &ttl
	id := bridgeRPC(t, b, "events/subscribe", p)["id"]
	if time.Until(s.expires) > 30*time.Second {
		t.Fatal("requested TTL exceeded")
	}
	b.active.expires = time.Now().Add(-time.Second)
	if b.Deliver(t.Context(), id.(string), testMessageID) == nil || s.id != "" {
		t.Fatal("expired delivery was not dropped")
	}
	if bridgeRPC(t, b, "events/subscribe", p)["id"] == id {
		t.Fatal("expiry retained old references")
	}
}

func TestDotBridgeCancelWhileVerifying(t *testing.T) {
	started := make(chan struct{})
	b, s, p := bridgeFixture(t, func(req *http.Request) (*http.Response, error) {
		close(started)
		<-req.Context().Done()
		return nil, context.Canceled
	})
	done := make(chan bool, 1)
	go func() { _, bad := b.subscription(t.Context(), false, p); done <- bad != nil }()
	<-started
	b.Close()
	select {
	case rejected := <-done:
		if !rejected || s.id != "" {
			t.Fatal("subscription was activated after close")
		}
	case <-time.After(time.Second):
		t.Fatal("closing the bridge must cancel an in-flight verification")
	}
}

func TestDotBridgeCallbackPolicy(t *testing.T) {
	for _, raw := range []string{"http://chatgpt.com", "https://localhost", "https://127.0.0.1", "https://chatgpt.com.example.org", "https://notopenai.com", "https://chatgpt.com:80", "https://user@chatgpt.com/path", "https://openai.com/path#fragment"} {
		for _, port := range []int{0, 8080} {
			if _, err := webhookClient(raw, port); err == nil {
				t.Fatal("unexpected webhook destination accepted")
			}
		}
	}
	for _, s := range []string{"127.0.0.1", "10.1.2.3", "0.0.0.0", "100.65.1.1", "192.0.2.1", "198.18.0.1", "169.254.1.9", "::1", "224.1.2.3", "255.255.255.255"} {
		if publicWebhookIP(netip.MustParseAddr(s)) {
			t.Fatal("nonpublic IP accepted")
		}
	}
	c, err := webhookClient("https://api.openai.com/test", 0)
	if err != nil || c.CheckRedirect(nil, nil) != http.ErrUseLastResponse || c.Transport.(*http.Transport).Proxy != nil {
		t.Fatal("unsafe webhook client")
	}
}
