package httpapi

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
)

// Simulate the subscriber only. The production gateway still handles both frames.
func TestDotGatewayRoundTrip(t *testing.T) {
	lab, params, references := dotLocalSubscriber(t, false)
	dotLoopbackExchange(t, lab, params, references)
}

func dotLocalSubscriber(t *testing.T, dialog bool) (*dotLab, dotParams, <-chan string) {
	t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	references := make(chan string, 1)
	callback := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		mid := r.Header.Get("webhook-id")
		mac := hmac.New(sha256.New, key)
		mac.Write([]byte(mid + "." + r.Header.Get("webhook-timestamp") + "."))
		mac.Write(raw)
		if !hmac.Equal([]byte("v1,"+base64.StdEncoding.EncodeToString(mac.Sum(nil))), []byte(r.Header.Get("webhook-signature"))) {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		var event struct {
			Type, Challenge, EventID, Name string
			Data                           map[string]string
		}
		if json.Unmarshal(raw, &event) != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if event.Type == "verification" && event.Challenge != "" {
			_ = json.NewEncoder(w).Encode(dotFields{"challenge": event.Challenge})
			return
		}
		if event.EventID != mid || event.Name != "message.created" || len(event.Data) != 1 || event.Data["message_id"] == "" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		references <- event.Data["message_id"]
		w.WriteHeader(http.StatusAccepted)
	}))
	t.Cleanup(callback.Close)
	lab := &dotLab{dialog: dialog, port: callback.Listener.Addr().(*net.TCPAddr).Port, ready: make(chan struct{}), reply: make(chan string, 1)}
	params := dotParams{Name: "message.created", Arguments: map[string]string{"channel_id": "mimi-lab"},
		Delivery: dotDelivery{Mode: "webhook", URL: callback.URL + "/events", Secret: "whsec_" + base64.StdEncoding.EncodeToString(key)}}
	if _, err := lab.subscribe("events/subscribe", params); err != nil {
		t.Fatal("signed verification failed")
	}
	return lab, params, references
}

func dotLoopbackExchange(t *testing.T, lab *dotLab, params dotParams, references <-chan string) {
	t.Helper()
	dotRoundTrip(t, func(text string) string {
		if lab.publish(text) != http.StatusAccepted || len(lab.reply) != 0 {
			t.Fatal("expected receipt only")
		}
		ref := <-references
		message, ok := lab.tool(dotParams{Name: "read_message", Arguments: map[string]string{"message_id": ref}})
		if !ok || message != dotQuestion {
			t.Fatal("incorrect message")
		}
		for _, args := range []map[string]string{
			{"message_id": "other", "text": "CHECK-1591"},
			{"message_id": ref, "text": "CHECK-1591", "channel_id": "other"},
			{"message_id": ref, "text": "unexpected content"},
		} {
			if _, ok := lab.tool(dotParams{Name: "reply", Arguments: args}); ok {
				t.Fatal("unscoped reply accepted")
			}
		}
		reply := dotParams{Name: "reply", Arguments: map[string]string{"message_id": ref, "text": "CHECK-1591"}}
		for range 2 {
			if _, ok := lab.tool(reply); !ok {
				t.Fatal("valid reply rejected")
			}
		}
		if len(lab.reply) != 1 {
			t.Fatal("expected a single reply")
		}
		if _, err := lab.subscribe("events/unsubscribe", params); err != nil {
			t.Fatal("unsubscribe failed")
		}
		if _, ok := lab.tool(reply); ok || lab.publish(text) != 0 {
			t.Fatal("revoked subscription still active")
		}
		return <-lab.reply
	})
}

func TestDotProbeSeparatesPrivateAndLoopbackCallbacks(t *testing.T) {
	for _, target := range []string{"http://localhost/events", "https://localhost/events", "https://invalid.example/events", "https://chatgpt.com.invalid.example/", "https://chatgpt.com:8080/"} {
		if _, err := dotCallbackClient(target, 0, 0); err == nil {
			t.Fatal("unexpected private callback accepted")
		}
		if _, err := dotCallbackClient(target, 0, 3128); err == nil {
			t.Fatal("proxy allowed an untrusted callback")
		}
	}
	if _, err := dotCallbackClient("https://chatgpt.com/events", 12345, 0); err == nil {
		t.Fatal("nonlocal callback in local mode")
	}
}
