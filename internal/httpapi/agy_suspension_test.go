package httpapi

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/setup"
)

func TestAgyDiscoveryReturnRecoversSuspensionFromResidentAdapter(t *testing.T) {
	suspension := filepath.Join(t.TempDir(), "suspended")
	r := newAgySuspensionTestRouter(t, `if IFS= read -r line; then
  case "$line" in
    'report suspension')
      printf 'mimi-agy-account-suspended %s\n' "$MIMI_INTERNAL_AGY_ACCOUNT_GENERATION" >&2
      : > "$MIMI_TEST_SUSPENSION"
      echo reported
      ;;
    *'"alignOnly":true'*)
      generation="$(printf '%s\n' "$line" | /usr/bin/sed -n 's/.*"generation":\([0-9]*\).*/\1/p')"
      if [ -f "$MIMI_TEST_SUSPENSION" ]; then
        printf '{"jsonrpc":"2.0","id":1,"result":{"generation":%s,"suspensionSource":"usage"}}\n' "$generation"
      fi
      ;;
  esac
fi
`, map[string]string{"MIMI_TEST_SUSPENSION": suspension})
	t.Setenv(agybridge.AgyBinaryEnvKey, "")
	delete(r.cfg.Agy.Env, agybridge.AgyBinaryEnvKey)
	primaryDir, fallbackDir := t.TempDir(), t.TempDir()
	r.cfg.Agy.Env["PATH"] = strings.Join([]string{primaryDir, fallbackDir}, string(os.PathListSeparator))
	primary, fallback := filepath.Join(primaryDir, "agy"), filepath.Join(fallbackDir, "agy")
	for path, version := range map[string]string{primary: "1.5.15", fallback: "1.5.14"} {
		script := fmt.Sprintf("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo %s; else echo fixture-model; fi\n", version)
		if err := os.WriteFile(path, []byte(script), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	discovery := setup.NewRuntimeDiscovery()
	lookPath := discovery.LookPath
	discovery.LookPath = func(path string, env []string) (string, error) {
		if path != primary && path != fallback {
			return "", exec.ErrNotFound
		}
		return lookPath(path, env)
	}
	discover := func() agyAdapterProbe {
		return r.currentAgyAdapterProbeFor(t.Context(), discovery, agyProbePairing)
	}
	initial := discover()
	if !initial.Healthy || initial.cliPath != primary {
		t.Fatalf("expected healthy primary CLI, got %+v", initial)
	}
	if _, err := r.ensureAgyAdapter(initial.Path, initial); err != nil {
		t.Fatal(err)
	}
	startedAt := r.agyAdapter.runningSince()
	if err := os.Rename(primary, primary+".gone"); err != nil {
		t.Fatal(err)
	}
	alternate := discover()
	if !alternate.Healthy || alternate.cliPath != fallback || alternate.generation <= initial.generation {
		t.Fatalf("expected discovery to select the fallback CLI, got %+v", alternate)
	}

	conn, _, err := r.agyAdapter.dial()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := fmt.Fprintln(conn, "report suspension"); err != nil {
		t.Fatal(err)
	}
	if line, err := bufio.NewReader(conn).ReadString('\n'); err != nil || line != "reported\n" {
		t.Fatalf("expected resident process to report suspension, got %q: %v", line, err)
	}
	if r.agyAdapterProbeSnapshot().suspended {
		t.Fatal("the primary adapter's suspension must not suspend the fallback CLI")
	}

	if err := os.Rename(primary+".gone", primary); err != nil {
		t.Fatal(err)
	}
	restored := discover()
	if restored.cliPath != primary || !restored.suspended || restored.generation <= alternate.generation {
		t.Fatalf("returning to the primary CLI must recover its resident suspension, got %+v", restored)
	}
	if _, err := r.ensureAgyAdapter(restored.Path, restored); err != nil {
		t.Fatal(err)
	}
	if running := r.agyAdapter.runningSince(); startedAt == nil || running == nil || !running.Equal(*startedAt) {
		t.Fatalf("expected to reuse the running adapter, started at %v before and %v after", startedAt, running)
	}
}

func TestAgyReplacementInheritsSuspensionBeforeWebSocketInitialize(t *testing.T) {
	dir := t.TempDir()
	startup := filepath.Join(dir, "startup")
	r := newAgySuspensionTestRouter(t, `while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s:%s:%s\n' "$MIMI_INTERNAL_AGY_ACCOUNT_GENERATION" "$MIMI_INTERNAL_AGY_ACCOUNT_SUSPENDED" "$MIMI_INTERNAL_AGY_ACCOUNT_MODELS_SUSPENDED" >> "$MIMI_TEST_STARTUP"
      printf '{"jsonrpc":"2.0","id":1,"result":{"userAgent":"mimi-agy-adapter/0.1.0"}}\n'
      ;;
  esac
done
`, map[string]string{"MIMI_TEST_STARTUP": startup})
	srv := httptest.NewServer(http.HandlerFunc(r.appServerAgyGatewayWS))
	t.Cleanup(srv.Close)
	initialize := func() string {
		t.Helper()
		conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http"), nil)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		if err := conn.WriteMessage(websocket.TextMessage, []byte(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`)); err != nil {
			t.Fatal(err)
		}
		_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
		_, payload, err := conn.ReadMessage()
		if err != nil {
			t.Fatal(err)
		}
		return string(payload)
	}
	baseline := initialize()
	if !strings.Contains(baseline, `"userAgent":"mimi-agy-adapter/0.1.0"`) {
		t.Fatalf("expected main-compatible initialize result, got %s", baseline)
	}
	probe := r.agyAdapterProbeSnapshot()
	r.observeAgyAdapterStderr(probe, agyAccountSuspendedLine+"0")
	r.agyAdapter.mu.Lock()
	cmd, done := r.agyAdapter.cmd, r.agyAdapter.done
	r.agyAdapter.mu.Unlock()
	terminateResidentAdapter("fake agy adapter", cmd, done)
	if got := initialize(); got != baseline {
		t.Fatalf("replacement WebSocket initialize changed: got %s want %s", got, baseline)
	}
	got, err := os.ReadFile(startup)
	gen := strconv.FormatUint(probe.generation, 10)
	if err != nil || string(got) != gen+":false:false\n"+gen+":true:false\n" {
		t.Fatalf("replacement must start with the host's suspended generation: got %q, err=%v", got, err)
	}
}

func TestPairingColdQualificationReusesOverlappingSlowAgyModels(t *testing.T) {
	r := newAgySuspensionTestRouter(t, `while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"id":1,"result":{"userAgent":"fixture"}}\n'
      ;;
  esac
done
`, map[string]string{})
	codex := false
	r.cfg.Codex.Enabled = &codex
	bin := r.cfg.Agy.Env[agybridge.AgyBinaryEnvKey]
	if err := os.WriteFile(bin, []byte(`#!/bin/sh
if [ "$1" = "--version" ]; then echo 1.5.14; exit 0; fi
echo models >> "$0.calls"
/bin/sleep 11
echo fixture-model
`), 0o700); err != nil {
		t.Fatal(err)
	}
	r.pairingStatus = newRuntimeStatusSnapshotCache(func(ctx context.Context) runtimeStatusResponse {
		return r.refreshPairingAssistants(ctx, explicitPairing)
	}, func() runtimeStatusResponse { return runtimeStatusResponse{} })
	r.pairingStatus.timeout = pairingRefreshTimeout
	t.Cleanup(r.pairingStatus.Close)

	refreshed := make(chan agyAdapterProbe, 1)
	go func() {
		refreshed <- r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
	}()
	waitForBootTest(t, "initial fake models probe", func() bool {
		_, err := os.Stat(bin + ".calls")
		return err == nil
	})
	// 配对从空快照开始。两次串行探测各需 11 秒，超过生产资格检查的 20 秒预算。
	const generation = "fixture-generation"
	if failure := r.checkPairingAssistant(t.Context(), generation, explicitPairing); failure != nil {
		t.Fatalf("healthy account must pass cold pairing within its budget as on main, got %+v", failure)
	}
	if probe := <-refreshed; !probe.Healthy || !r.pairingAssistantStillFresh(generation) {
		t.Fatalf("expected fresh pairing evidence for the healthy manual probe: %+v", probe)
	}
	if got, err := os.ReadFile(bin + ".calls"); err != nil || string(got) != "models\n" {
		t.Fatalf("overlapping qualification must share the models probe: got %q, err=%v", got, err)
	}
}

func TestAgyColdQuotaSuspensionKeepsMainRateLimitsResponse(t *testing.T) {
	dir := t.TempDir()
	requested, release := filepath.Join(dir, "requested"), filepath.Join(dir, "release")
	adapterQuota := filepath.Join(dir, "adapter-quota")
	r := newAgySuspensionTestRouter(t, `while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":1,"result":{"userAgent":"mimi-agy-adapter/0.1.0"}}\n'
      ;;
    *'"method":"account/rateLimits/read"'*)
      echo requested >> "$MIMI_TEST_REQUESTED"
      while [ ! -f "$MIMI_TEST_RELEASE" ]; do /bin/sleep 0.01; done
      printf '{"id":2,"result":{"rateLimits":{"limitId":"agy","limitName":"Gemini","availability":"unavailable","unavailableReason":"headless_statusline_unavailable"}}}\n'
      ;;
    *'"method":"mimi/internal/agy/account-probe"'*'"quotaOnly":true'*)
      if [ -f "$MIMI_TEST_ADAPTER_QUOTA" ]; then
        printf '{"id":2,"result":{"rateLimits":{"limitId":"agy","limitName":"Gemini","planType":"Google AI Ultra","availability":"available","primary":{"usedPercent":15}}}}\n'
      else
        printf '{"id":2,"result":{"rateLimits":{"availability":"unavailable"}}}\n'
      fi
      ;;
  esac
done
`, map[string]string{"MIMI_TEST_REQUESTED": requested, "MIMI_TEST_RELEASE": release, "MIMI_TEST_ADAPTER_QUOTA": adapterQuota})
	touch := func(path string) {
		t.Helper()
		if err := os.WriteFile(path, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	touch(release)
	baseline := r.probeAgyRuntime(t.Context())
	if baseline.State != runtimeStateAvailable || baseline.RateLimits == nil || baseline.RateLimits.Availability != "unavailable" {
		t.Fatalf("expected main's cold /usage failure mapping, got %+v", baseline)
	}
	for _, file := range []string{requested, release} {
		if err := os.Remove(file); err != nil {
			t.Fatal(err)
		}
	}
	replied := make(chan runtimeAccountStatus, 1)
	go func() { replied <- r.probeAgyRuntime(t.Context()) }()
	waitForBootTest(t, "fake agy quota RPC", func() bool {
		_, err := os.Stat(requested)
		return err == nil
	})
	r.observeAgyAdapterStderr(r.agyAdapterProbeSnapshot(), agyAccountSuspendedLine+"0")
	touch(release)
	want, _ := json.Marshal(baseline)
	for _, status := range []runtimeAccountStatus{<-replied, r.probeAgyRuntime(t.Context())} {
		got, _ := json.Marshal(status)
		if string(got) != string(want) {
			t.Errorf("cold quota response changed after suspension: got %s want %s", got, want)
		}
	}
	// main 可读到仅由 adapter 预热拿到的旧额度，宿主缓存为空也应保留这份回退。
	touch(adapterQuota)
	cached := r.probeAgyRuntime(t.Context())
	if cached.State != runtimeStateConnected || cached.PlanType != "Google AI Ultra" ||
		cached.RateLimits == nil || cached.RateLimits.Primary == nil ||
		cached.RateLimits.Primary.UsedPercent == nil || *cached.RateLimits.Primary.UsedPercent != 15 {
		t.Errorf("expected the adapter-only cached quota and plan, got %+v", cached)
	}
	if got, err := os.ReadFile(requested); err != nil || string(got) != "requested\n" {
		t.Fatalf("suspended status must not launch another quota probe: %q, %v", got, err)
	}
}

func newAgySuspensionTestRouter(t *testing.T, body string, fixtureEnv map[string]string) *Router {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	adapter := writeTestBridge(t, body)
	for suffix, content := range map[string]string{
		".version":      "mimi-agy-adapter 0.1.0",
		".capabilities": `{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize","account/rateLimits/read"],"agy":{"minimumVersion":"1.5.0"}}`,
	} {
		if err := os.WriteFile(adapter+suffix, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	home := t.TempDir()
	fakeAgy := filepath.Join(home, "fake-agy")
	if err := os.WriteFile(fakeAgy, []byte("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 1.5.14; else echo fixture-model; fi\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	fixtureEnv["HOME"] = home
	fixtureEnv[agybridge.AgyBinaryEnvKey] = fakeAgy
	r := &Router{
		upgrader:   websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }},
		agyAdapter: newAgyAdapterSupervisor(),
		cfg: config.Config{Agy: config.AgyConfig{
			Enabled: true, AdapterBin: adapter, MaxConcurrentSessions: 2, Env: fixtureEnv,
		}},
	}
	t.Cleanup(r.agyAdapter.shutdown)
	return r
}
