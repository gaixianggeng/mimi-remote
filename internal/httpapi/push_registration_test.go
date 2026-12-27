package httpapi

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
)

const registrationPath = "/api/push/v2/registration"

func requestRegistration(t *testing.T, server *httptest.Server, method, path, proof string, body map[string]any, want int) map[string]any {
	t.Helper()
	data, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest(method, server.URL+path, bytes.NewReader(data))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+testToken)
	req.Header.Set("X-Mimi-Push-Ticket", proof)
	res, err := server.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != want {
		t.Fatalf("%s: got %d want %d", method, res.StatusCode, want)
	}
	var result map[string]any
	if err := json.NewDecoder(res.Body).Decode(&result); err != nil {
		t.Fatal(err)
	}
	if _, ok := result["ticket"]; ok {
		t.Fatal("response exposed ticket")
	}
	return result
}

func registrationRequest(op, candidate string, version int) map[string]any {
	return map[string]any{"device_id": "phone", "ticket": candidate, "platform": "ios",
		"terminal_only": true, "expires_at": time.Now().Add(25 * 24 * time.Hour).UTC().Format(time.RFC3339),
		"registration_version": version, "operation_id": op}
}

func TestPushRegistrationCASAndLegacyIsolation(t *testing.T) {
	provider := newFakePushProvider(t)
	server, _ := pushTestFixture(t, "ws://unused", provider.server.URL)
	lookup := registrationPath + "?device_id=phone"
	if requestRegistration(t, server, "GET", lookup, "", nil, 200)["status"] != "missing" {
		t.Fatal("missing slot")
	}
	registerPushDeviceWithFields(t, server, "phone", map[string]any{"ticket": "old"})
	put := registrationRequest("upgrade", "new", 0)
	requestRegistration(t, server, "GET", lookup, "wrong", nil, 403)
	requestRegistration(t, server, "PUT", registrationPath, "", put, 403)
	if read := requestRegistration(t, server, "GET", lookup, "old", nil, 200); read["registration_version"] != float64(0) {
		t.Fatal("legacy version")
	}
	for i := 0; i < 2; i++ {
		if got := requestRegistration(t, server, "PUT", registrationPath, "old", put, 200); got["status"] != "active" || got["registration_version"] != float64(1) {
			t.Fatal("upgrade must be idempotent")
		}
	}
	read := requestRegistration(t, server, "GET", lookup, "new", nil, 200)
	if read["operation_id"] != "upgrade" || read["needs_refresh"] != false {
		t.Fatal("cannot recover after a lost response")
	}
	requestRegistration(t, server, "GET", lookup, "old", nil, 403)
	if devices := requestRegistration(t, server, "GET", "/api/push/status", "", nil, 200)["devices"].([]any); len(devices) != 0 {
		t.Fatal("v1 leaked upgraded slot")
	}
	requestRegistration(t, server, "POST", "/api/push/devices", "", put, 409)
	requestRegistration(t, server, "DELETE", "/api/push/devices?device_id=phone", "", nil, 409)
	requestRegistration(t, server, "PUT", registrationPath, "new", registrationRequest("stale", "other", 0), 409)
	remove := map[string]any{"device_id": "phone", "operation_id": "remove", "registration_version": 1}
	requestRegistration(t, server, "DELETE", registrationPath, "wrong", remove, 403)
	requestRegistration(t, server, "DELETE", registrationPath, "new", remove, 200)
	requestRegistration(t, server, "DELETE", registrationPath, "new", remove, 200)
	if retired := requestRegistration(t, server, "GET", lookup, "", nil, 200); retired["status"] != "retired" || retired["registration_version"] != float64(0) || len(retired) != 3 {
		t.Fatal("retired registration must only expose empty slot metadata")
	}
	requestRegistration(t, server, "PUT", registrationPath, "old", put, 409)
	requestRegistration(t, server, "PUT", registrationPath, "", registrationRequest("new-generation", "next", 0), 200)
	requestRegistration(t, server, "DELETE", registrationPath, "new", remove, 403)
	if requestRegistration(t, server, "GET", lookup, "next", nil, 200)["status"] != "active" {
		t.Fatal("replacement removed")
	}
}

func TestPushRegistrationChecksRouteOwnershipAndAuthorization(t *testing.T) {
	provider := newFakePushProvider(t)
	server, router := pushTestFixture(t, "ws://unused", provider.server.URL)
	requestRegistration(t, server, "PUT", registrationPath, "", registrationRequest("register", "current", 0), 200)
	deliver := func(turn, cwd string) string {
		message := pushbridge.Message{Runtime: "codex", ThreadID: "thread-1", Event: pushbridge.EventTurnCompleted, MessageID: turn, CWD: cwd}
		router.push.PrepareMessage(message)(t.Context())
		provider.mu.Lock()
		defer provider.mu.Unlock()
		return "/api/push/actions/route?device_id=phone&action_id=" + provider.received[len(provider.received)-1]["action_id"].(string)
	}
	route := deliver("first", router.cfg.Projects[0].Path)
	requestRegistration(t, server, "GET", route, "", nil, 403)
	requestRegistration(t, server, "GET", route, "wrong", nil, 403)
	requestRegistration(t, server, "GET", route, "current", nil, 200)
	if body := requestRegistration(t, server, "GET", deliver("revoked", ""), "current", nil, 403); body["thread_id"] != nil || body["cwd"] != nil {
		t.Fatal("unauthorized route leaked")
	}
	requestRegistration(t, server, "PUT", registrationPath, "current", registrationRequest("rotate", "new", 1), 200)
	requestRegistration(t, server, "GET", route, "current", nil, 403)
	requestRegistration(t, server, "GET", route, "new", nil, 200)
	requestRegistration(t, server, "DELETE", registrationPath, "new", map[string]any{"device_id": "phone", "operation_id": "remove", "registration_version": 2}, 200)
	requestRegistration(t, server, "PUT", registrationPath, "", registrationRequest("reset", "third", 0), 200)
	requestRegistration(t, server, "GET", route, "third", nil, 403)
}

func TestPausedLegacyRegistrationRefreshEvenWithLongExpiry(t *testing.T) {
	provider := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(401)
		json.NewEncoder(w).Encode(map[string]string{"error": "invalid_ticket"})
	}))
	defer provider.Close()
	server, router := pushTestFixture(t, "ws://unused", provider.URL)
	registerPushDevice(t, server, "phone")
	router.push.PrepareMessage(pushbridge.Message{Runtime: "codex", ThreadID: "thread", MessageID: "first", Event: pushbridge.EventTurnCompleted})(t.Context())
	if len(router.push.Devices().Active()) != 0 {
		t.Fatal("invalid ticket remains active")
	}
	body := requestRegistration(t, server, "GET", "/api/push/status", "", nil, 200)
	d := body["devices"].([]any)[0].(map[string]any)
	if d["status"] != "paused" || d["reason"] != "invalid_ticket" || d["needs_refresh"] != true || body["supports_registration_v2"] != true {
		t.Fatal("paused state missing")
	}
	registerPushDeviceWithFields(t, server, "phone", map[string]any{"ticket": "replacement"})
	if len(router.push.Devices().Active()) != 1 {
		t.Fatal("replacement did not restore delivery")
	}
}
