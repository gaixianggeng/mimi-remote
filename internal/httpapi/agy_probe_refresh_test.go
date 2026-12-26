package httpapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/claudebridge"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/setup"
)

func fetchAppServerConfigChannel(t *testing.T, handler http.Handler, runtimeID string) appServerChannel {
	t.Helper()
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, authedRequest(t, http.MethodGet, "/api/app-server/config", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/app-server/config status=%d body=%s", rec.Code, rec.Body.String())
	}
	var resp appServerConfigResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode app-server config: %v body=%s", err, rec.Body.String())
	}
	for _, ch := range resp.Channels {
		if ch.ID == runtimeID {
			return ch
		}
	}
	t.Fatalf("channel %q not found in /api/app-server/config response: %+v", runtimeID, resp.Channels)
	return appServerChannel{}
}

func waitForCondition(t *testing.T, desc string, timeout time.Duration, check func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if check() {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", desc)
}

func TestAgyConfigStaleSignedInProbeReturnsImmediatelyAndDeduplicatesBackgroundRefresh(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	startedFile := filepath.Join(dir, "models.started")
	releaseFile := filepath.Join(dir, "models.release")
	callsFile := filepath.Join(dir, "models.calls")

	fastScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
echo "gemini-4-carbon"
exit 0
`
	if err := os.WriteFile(agyPath, []byte(fastScript), 0o755); err != nil {
		t.Fatal(err)
	}

	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterPath
		cfg.Agy.MaxConcurrentSessions = 2
		cfg.Agy.Env = map[string]string{
			"PATH":                    dir,
			agybridge.AgyBinaryEnvKey: agyPath,
		}
	})
	t.Cleanup(router.Shutdown)

	// 1) 冷启动同步探测，建立已登录健康快照。
	warm := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
	if !warm.GatewayAvailable || warm.Bridge == nil || warm.Bridge.Status != "ready" {
		t.Fatalf("expected warm agy channel ready, got %+v", warm)
	}

	// 2) 切换为受控慢探测脚本，并令 agyAuthSignedInCacheTTL 过期。
	slowScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
echo models >> "` + callsFile + `"
: > "` + startedFile + `"
while [ ! -f "` + releaseFile + `" ]; do /bin/sleep 0.02; done
echo "gemini-4-carbon"
exit 0
`
	if err := os.WriteFile(agyPath, []byte(slowScript), 0o755); err != nil {
		t.Fatal(err)
	}
	staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
	router.agyMu.Lock()
	router.agyProbe.CheckedAt = staleAt
	router.agyAuth.checkedAt = staleAt
	router.agyMu.Unlock()

	// 3) 并发发起多个全量 /api/app-server/config 请求，必须毫秒级返回现有快照且不阻塞。
	const callers = 5
	var wg sync.WaitGroup
	results := make([]appServerChannel, callers)
	elapsed := make([]time.Duration, callers)
	for i := range callers {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			start := time.Now()
			results[idx] = fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
			elapsed[idx] = time.Since(start)
		}(i)
	}
	wg.Wait()

	for i := range callers {
		if !results[i].GatewayAvailable || results[i].Bridge == nil || results[i].Bridge.Status != "ready" {
			t.Fatalf("caller %d expected cached ready channel, got %+v", i, results[i])
		}
		if elapsed[i] > 500*time.Millisecond {
			t.Fatalf("caller %d blocked on stale agy probe for %s", i, elapsed[i])
		}
	}

	// 4) 后台单飞刷新已启动且只执行一次 models 探测。
	waitForCondition(t, "background agy models probe start", 3*time.Second, func() bool {
		_, err := os.Stat(startedFile)
		return err == nil
	})
	// 再发一次请求确认在途期间仍不阻塞、不重复起第二个刷新。
	midStart := time.Now()
	midCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
	if !midCh.GatewayAvailable || time.Since(midStart) > 500*time.Millisecond {
		t.Fatalf("in-flight config call should return cached ready immediately, got %+v in %s", midCh, time.Since(midStart))
	}

	if err := os.WriteFile(releaseFile, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	waitForCondition(t, "background agy refresh completion", 3*time.Second, func() bool {
		router.agyMu.Lock()
		defer router.agyMu.Unlock()
		return !router.agyBgRefreshRunning && router.agyAuth.checkedAt.After(staleAt) && router.agyProbe.CheckedAt.After(staleAt)
	})

	callsRaw, err := os.ReadFile(callsFile)
	if err != nil {
		t.Fatal(err)
	}
	if count := strings.Count(string(callsRaw), "models\n"); count != 1 {
		t.Fatalf("expected single-flight background refresh to run models exactly once, got %d (%q)", count, string(callsRaw))
	}
}

func TestAgyBackgroundRefreshPropagatesSignedOutSuspensionAndTimeout(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}

	t.Run("signed_out", func(t *testing.T) {
		dir := t.TempDir()
		adapterPath := writeFakeAgyAdapterScript(t, dir)
		agyPath := filepath.Join(dir, "agy")
		signedOutMarker := filepath.Join(dir, "signed_out")
		releaseFile := filepath.Join(dir, "release")
		script := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
if [ -f "` + signedOutMarker + `" ]; then
  while [ ! -f "` + releaseFile + `" ]; do /bin/sleep 0.02; done
  echo "Error: Please sign in to view available models." >&2
  exit 1
fi
echo "gemini-4-carbon"
exit 0
`
		if err := os.WriteFile(agyPath, []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
		upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
		handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
			cfg.Agy.Enabled = true
			cfg.Agy.AdapterBin = adapterPath
			cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
		})
		t.Cleanup(router.Shutdown)

		if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
			t.Fatalf("expected initial ready channel, got %+v", ch)
		}
		if err := os.WriteFile(signedOutMarker, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
		router.agyMu.Lock()
		router.agyProbe.CheckedAt = staleAt
		router.agyAuth.checkedAt = staleAt
		router.agyMu.Unlock()

		start := time.Now()
		staleCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
		if !staleCh.GatewayAvailable || time.Since(start) > 500*time.Millisecond {
			t.Fatalf("expected non-blocking stale ready channel, got %+v in %s", staleCh, time.Since(start))
		}
		if err := os.WriteFile(releaseFile, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		waitForCondition(t, "signed_out state convergence", 3*time.Second, func() bool {
			return router.agyAdapterProbeSnapshot().Status == "agy_signed_out"
		})
		nextCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
		if nextCh.GatewayAvailable || nextCh.Bridge == nil || nextCh.Bridge.Status != "agy_signed_out" {
			t.Fatalf("expected subsequent config to reflect agy_signed_out, got %+v", nextCh)
		}
	})

	t.Run("tos_suspension_and_manual_recovery", func(t *testing.T) {
		dir := t.TempDir()
		adapterPath := writeFakeAgyAdapterScript(t, dir)
		agyPath := filepath.Join(dir, "agy")
		suspendMarker := filepath.Join(dir, "suspended")
		callsFile := filepath.Join(dir, "models.calls")
		const denial = "This service has been disabled in this account for violation of Terms of Service."
		script := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
echo models >> "` + callsFile + `"
if [ -f "` + suspendMarker + `" ]; then
  echo "` + denial + `" >&2
  exit 1
fi
echo "gemini-4-carbon"
exit 0
`
		if err := os.WriteFile(agyPath, []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
		upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
		handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
			cfg.Agy.Enabled = true
			cfg.Agy.AdapterBin = adapterPath
			cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
		})
		t.Cleanup(router.Shutdown)

		if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
			t.Fatalf("expected initial ready channel, got %+v", ch)
		}
		if err := os.WriteFile(suspendMarker, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
		router.agyMu.Lock()
		router.agyProbe.CheckedAt = staleAt
		router.agyAuth.checkedAt = staleAt
		router.agyMu.Unlock()

		// 触发后台刷新。
		_ = fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
		waitForCondition(t, "tos suspension convergence", 3*time.Second, func() bool {
			snap := router.agyAdapterProbeSnapshot()
			return snap.suspended && !snap.Healthy && snap.Status == "agy_auth_unknown"
		})
		afterCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
		if afterCh.GatewayAvailable || afterCh.Bridge == nil || afterCh.Bridge.Status != "agy_auth_unknown" || afterCh.Bridge.LastProbeError != denial {
			t.Fatalf("expected config to expose suspension diagnostic, got %+v", afterCh)
		}

		// 停用后即使缓存再次过期，常规 config 请求也不得重试 models。
		callsBefore, err := os.ReadFile(callsFile)
		if err != nil {
			t.Fatal(err)
		}
		router.agyMu.Lock()
		router.agyProbe.CheckedAt = time.Now().UTC().Add(-time.Hour)
		router.agyAuth.checkedAt = router.agyProbe.CheckedAt
		router.agyMu.Unlock()
		for range 3 {
			if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); ch.GatewayAvailable {
				t.Fatalf("suspended channel must remain unavailable on background config reads, got %+v", ch)
			}
		}
		callsAfter, err := os.ReadFile(callsFile)
		if err != nil {
			t.Fatal(err)
		}
		if string(callsAfter) != string(callsBefore) {
			t.Fatalf("suspended account must not retry models on regular config reads: before=%q after=%q", callsBefore, callsAfter)
		}

		// 移除停用标记后，显式手动刷新可同步恢复。
		if err := os.Remove(suspendMarker); err != nil {
			t.Fatal(err)
		}
		recovered := router.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
		if !recovered.Healthy || recovered.suspended || recovered.Status != "ready" {
			t.Fatalf("manual refresh must synchronously recover from suspension, got %+v", recovered)
		}
	})

	t.Run("timeout_becomes_unknown", func(t *testing.T) {
		oldTimeout := agyAuthProbeTimeout
		agyAuthProbeTimeout = 150 * time.Millisecond
		t.Cleanup(func() { agyAuthProbeTimeout = oldTimeout })

		dir := t.TempDir()
		adapterPath := writeFakeAgyAdapterScript(t, dir)
		agyPath := filepath.Join(dir, "agy")
		hangMarker := filepath.Join(dir, "hang")
		script := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
if [ -f "` + hangMarker + `" ]; then exec /bin/sleep 2; fi
echo "gemini-4-carbon"
exit 0
`
		if err := os.WriteFile(agyPath, []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
		upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
		handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
			cfg.Agy.Enabled = true
			cfg.Agy.AdapterBin = adapterPath
			cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
		})
		t.Cleanup(router.Shutdown)

		if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
			t.Fatalf("expected initial ready channel, got %+v", ch)
		}
		if err := os.WriteFile(hangMarker, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
		router.agyMu.Lock()
		router.agyProbe.CheckedAt = staleAt
		router.agyAuth.checkedAt = staleAt
		router.agyMu.Unlock()

		start := time.Now()
		ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
		if !ch.GatewayAvailable || time.Since(start) > 100*time.Millisecond {
			t.Fatalf("expected non-blocking cached ready before background timeout, got %+v in %s", ch, time.Since(start))
		}
		waitForCondition(t, "timeout agy_auth_unknown convergence", 3*time.Second, func() bool {
			snap := router.agyAdapterProbeSnapshot()
			return !snap.Healthy && snap.Status == "agy_auth_unknown"
		})
		afterCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
		if afterCh.GatewayAvailable || afterCh.Bridge == nil || afterCh.Bridge.Status != "agy_auth_unknown" {
			t.Fatalf("expected subsequent config to report agy_auth_unknown, got %+v", afterCh)
		}
	})
}

func TestAgyBackgroundRefreshDoesNotOverwriteBinaryRemovalOrBlockAdapterEnsure(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	startedFile := filepath.Join(dir, "models.started")
	releaseFile := filepath.Join(dir, "models.release")

	router := newAgySuspensionTestRouter(t, `while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":1,"result":{"userAgent":"mimi-agy-adapter/0.1.0"}}\n'
      ;;
  esac
done
`, map[string]string{})
	t.Cleanup(router.Shutdown)
	agyPath := router.cfg.Agy.Env[agybridge.AgyBinaryEnvKey]

	initial := router.currentAgyAdapterProbe()
	if !initial.Healthy || initial.Status != "ready" {
		t.Fatalf("expected initial ready probe, got %+v", initial)
	}
	if _, err := router.ensureAgyAdapter(initial.Path, initial); err != nil {
		t.Fatalf("start resident agy adapter: %v", err)
	}

	slowScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
: > "` + startedFile + `"
while [ ! -f "` + releaseFile + `" ]; do /bin/sleep 0.02; done
echo "gemini-4-carbon"
exit 0
`
	if err := os.WriteFile(agyPath, []byte(slowScript), 0o755); err != nil {
		t.Fatal(err)
	}
	staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
	router.agyMu.Lock()
	router.agyProbe.CheckedAt = staleAt
	router.agyAuth.checkedAt = staleAt
	router.agyMu.Unlock()

	// 触发后台慢刷新。
	if ch := router.agyChannelConfig(httptest.NewRequest(http.MethodGet, "http://127.0.0.1:8787/api/app-server/config", nil)); !ch.GatewayAvailable {
		t.Fatalf("expected cached ready channel, got %+v", ch)
	}
	waitForCondition(t, "background slow models start", 3*time.Second, func() bool {
		_, err := os.Stat(startedFile)
		return err == nil
	})

	// 1) 后台慢 models 探测期间，ensureAgyAdapter（WS 建连关键路径）不能被阻塞。
	ensureStart := time.Now()
	if _, err := router.ensureAgyAdapter(initial.Path, initial); err != nil {
		t.Fatalf("ensureAgyAdapter failed during background probe: %v", err)
	}
	if elapsed := time.Since(ensureStart); elapsed > 500*time.Millisecond {
		t.Fatalf("ensureAgyAdapter blocked on background models refresh for %s", elapsed)
	}

	// 2) 后台刷新进行中移除 agy 二进制，前台必须立即失效为 agy_missing；
	//    随后晚到的旧后台成功结果不得把状态覆盖回 ready。
	if err := os.Remove(agyPath); err != nil {
		t.Fatal(err)
	}
	missingCh := router.agyChannelConfig(httptest.NewRequest(http.MethodGet, "http://127.0.0.1:8787/api/app-server/config", nil))
	if missingCh.GatewayAvailable || missingCh.Bridge == nil || missingCh.Bridge.Status != "agy_missing" {
		t.Fatalf("expected immediate agy_missing after binary removal, got %+v", missingCh)
	}
	if err := os.WriteFile(releaseFile, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	waitForCondition(t, "background refresh goroutine exit", 3*time.Second, func() bool {
		router.agyMu.Lock()
		defer router.agyMu.Unlock()
		return !router.agyBgRefreshRunning
	})
	if snap := router.agyAdapterProbeSnapshot(); snap.Healthy || snap.Status != "agy_missing" {
		t.Fatalf("stale background refresh must not overwrite agy_missing, got %+v", snap)
	}
	router.agyMu.Lock()
	authCheckedAt := router.agyAuth.checkedAt
	router.agyMu.Unlock()
	if !authCheckedAt.IsZero() {
		t.Fatalf("stale background refresh after binary removal must not repopulate agyAuth cache, got checkedAt=%v", authCheckedAt)
	}
}

func TestAgyManualRefreshStillBlocksForFreshStateWhenSignedInCacheStale(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	signedOutMarker := filepath.Join(dir, "signed_out")
	script := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
if [ -f "` + signedOutMarker + `" ]; then
  /bin/sleep 0.1
  echo "Error: Please sign in to view available models." >&2
  exit 1
fi
echo "gemini-4-carbon"
exit 0
`
	if err := os.WriteFile(agyPath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterPath
		cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
	})
	t.Cleanup(router.Shutdown)

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected initial ready channel, got %+v", ch)
	}
	if err := os.WriteFile(signedOutMarker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
	router.agyMu.Lock()
	router.agyProbe.CheckedAt = staleAt
	router.agyAuth.checkedAt = staleAt
	router.agyMu.Unlock()

	// 手动诊断/刷新（/api/runtime/status?refresh=wait）必须同步拿到最新 signed_out 状态。
	rec := httptest.NewRecorder()
	req := authedRequest(t, http.MethodGet, "/api/runtime/status?refresh=wait", nil)
	req.RemoteAddr = "127.0.0.1:44123"
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("runtime status manual refresh failed: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var statusResp runtimeStatusResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &statusResp); err != nil {
		t.Fatalf("decode runtime status: %v", err)
	}
	var agyStatus *runtimeAccountStatus
	for i := range statusResp.Runtimes {
		if statusResp.Runtimes[i].ID == appServerRuntimeAgyID {
			agyStatus = &statusResp.Runtimes[i]
			break
		}
	}
	if agyStatus == nil || agyStatus.State != runtimeStateSignedOut || agyStatus.Reason != "agy_signed_out" {
		t.Fatalf("manual refresh must synchronously reflect agy_signed_out, got %+v", agyStatus)
	}
}

func TestClaudeConfigStaleHealthyProbeReturnsImmediatelyAndDeduplicatesBackgroundRefresh(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	startedFile := filepath.Join(dir, "claude.started")
	releaseFile := filepath.Join(dir, "claude.release")
	callsFile := filepath.Join(dir, "claude.calls")
	failMarker := filepath.Join(dir, "claude.fail")
	bridgePath := filepath.Join(dir, "fake-claude-bridge")
	bridgeScript := `#!/bin/sh
if [ "$1" = "--version" ]; then
  if [ -f "` + failMarker + `" ]; then
    echo version >> "` + callsFile + `"
    : > "` + startedFile + `"
    while [ ! -f "` + releaseFile + `" ]; do /bin/sleep 0.02; done
    exit 1
  fi
  echo "alleycat-claude-bridge ` + claudebridge.MinimumVersion + `"
  exit 0
fi
exit 0
`
	if err := os.WriteFile(bridgePath, []byte(bridgeScript), 0o755); err != nil {
		t.Fatal(err)
	}
	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Claude.Enabled = true
		cfg.Claude.BridgeBin = bridgePath
		configureTestClaudeCLI(t, &cfg.Claude)
	})
	t.Cleanup(router.Shutdown)

	// 冷启动建立健康快照。
	warm := fetchAppServerConfigChannel(t, handler, appServerRuntimeClaudeID)
	if !warm.GatewayAvailable || warm.Bridge == nil || warm.Bridge.Status != "ready" {
		t.Fatalf("expected warm claude channel ready, got %+v", warm)
	}

	// 令健康快照过期并开启受控慢失败探测。
	if err := os.WriteFile(failMarker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	router.claudeMu.Lock()
	router.claudeProbe.CheckedAt = time.Now().UTC().Add(-claudeBridgeProbeCacheTTL - time.Second)
	router.claudeMu.Unlock()

	const callers = 4
	var wg sync.WaitGroup
	for range callers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			start := time.Now()
			ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeClaudeID)
			if !ch.GatewayAvailable {
				t.Errorf("expected cached ready claude channel during background refresh, got %+v", ch)
			}
			if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
				t.Errorf("config blocked on stale claude bridge probe for %s", elapsed)
			}
		}()
	}
	wg.Wait()

	waitForCondition(t, "background claude bridge refresh start", 3*time.Second, func() bool {
		_, err := os.Stat(startedFile)
		return err == nil
	})
	if err := os.WriteFile(releaseFile, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	waitForCondition(t, "background claude bridge refresh failure convergence", 3*time.Second, func() bool {
		probe := router.claudeBridgeProbe()
		return !probe.Healthy && probe.Status == "missing_version"
	})
	afterCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeClaudeID)
	if afterCh.GatewayAvailable || afterCh.Bridge == nil || afterCh.Bridge.Status != "missing_version" {
		t.Fatalf("expected subsequent config to reflect missing_version, got %+v", afterCh)
	}
	callsRaw, err := os.ReadFile(callsFile)
	if err != nil {
		t.Fatal(err)
	}
	if count := strings.Count(string(callsRaw), "version\n"); count != 1 {
		t.Fatalf("expected single-flight claude background refresh, got %d (%q)", count, string(callsRaw))
	}
}

func TestAgyBackgroundRefreshHonorsRouterShutdown(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	startedFile := filepath.Join(dir, "models.started")
	hangMarker := filepath.Join(dir, "hang")
	script := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
if [ -f "` + hangMarker + `" ]; then
  : > "` + startedFile + `"
  exec /bin/sleep 10
fi
echo "gemini-4-carbon"
exit 0
`
	if err := os.WriteFile(agyPath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterPath
		cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
	})

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected initial ready channel, got %+v", ch)
	}
	if err := os.WriteFile(hangMarker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
	router.agyMu.Lock()
	router.agyProbe.CheckedAt = staleAt
	router.agyAuth.checkedAt = staleAt
	router.agyMu.Unlock()

	_ = fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
	waitForCondition(t, "hanging background probe start", 3*time.Second, func() bool {
		_, err := os.Stat(startedFile)
		return err == nil
	})

	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	done := make(chan struct{})
	go func() {
		router.Shutdown()
		close(done)
	}()
	select {
	case <-done:
	case <-ctx.Done():
		t.Fatal("Router.Shutdown did not cancel and drain background agy refresh in time")
	}
}

func TestAgyManualRefreshDoesNotOverwriteConcurrentCLIRemoval(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}

	cases := []struct {
		name         string
		modelsResult string
	}{
		{
			name:         "healthy_models_result",
			modelsResult: "echo \"gemini-4-carbon\"\nexit 0",
		},
		{
			name:         "unknown_models_error",
			modelsResult: "echo \"temporary failure\" >&2\nexit 1",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			adapterPath := writeFakeAgyAdapterScript(t, dir)
			agyPath := filepath.Join(dir, "agy")
			startedFile := filepath.Join(dir, "models.started")
			releaseFile := filepath.Join(dir, "models.release")

			fastScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
echo "gemini-4-carbon"
exit 0
`
			if err := os.WriteFile(agyPath, []byte(fastScript), 0o755); err != nil {
				t.Fatal(err)
			}

			upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
			handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
				cfg.Agy.Enabled = true
				cfg.Agy.AdapterBin = adapterPath
				cfg.Agy.Env = map[string]string{
					"PATH":                    dir,
					agybridge.AgyBinaryEnvKey: agyPath,
				}
			})
			t.Cleanup(router.Shutdown)

			// 1) 预置健康缓存。
			if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Status != "ready" {
				t.Fatalf("expected warm ready channel, got %+v", ch)
			}

			// 2) 切换为阻塞 models 查询的脚本并启动并发手动刷新。
			blockedScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
: > "` + startedFile + `"
while [ ! -f "` + releaseFile + `" ]; do /bin/sleep 0.02; done
` + tc.modelsResult + `
`
			if err := os.WriteFile(agyPath, []byte(blockedScript), 0o755); err != nil {
				t.Fatal(err)
			}

			manualProbeCh := make(chan agyAdapterProbe, 1)
			go func() {
				manualProbeCh <- router.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
			}()
			waitForCondition(t, "manual refresh models probe start", 3*time.Second, func() bool {
				_, err := os.Stat(startedFile)
				return err == nil
			})

			// 3) 移走 CLI，普通配置请求立即失效缓存并返回 agy_missing。
			if err := os.Remove(agyPath); err != nil {
				t.Fatal(err)
			}
			missingCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
			if missingCh.GatewayAvailable || missingCh.Bridge == nil || missingCh.Bridge.Status != "agy_missing" {
				t.Fatalf("expected regular config request to report agy_missing immediately, got %+v", missingCh)
			}

			// 4) 释放手动刷新的 models 查询，断言手动响应和缓存均保持 agy_missing。
			if err := os.WriteFile(releaseFile, nil, 0o600); err != nil {
				t.Fatal(err)
			}
			var manualProbe agyAdapterProbe
			select {
			case manualProbe = <-manualProbeCh:
			case <-time.After(5 * time.Second):
				t.Fatal("timed out waiting for manual refresh to finish")
			}
			if manualProbe.Healthy || manualProbe.Status != "agy_missing" {
				t.Fatalf("manual refresh response must remain agy_missing after concurrent CLI removal, got %+v", manualProbe)
			}
			if snap := router.agyAdapterProbeSnapshot(); snap.Healthy || snap.Status != "agy_missing" {
				t.Fatalf("cached probe must remain agy_missing after manual refresh finishes, got %+v", snap)
			}
			router.agyMu.Lock()
			authCheckedAt := router.agyAuth.checkedAt
			router.agyMu.Unlock()
			if !authCheckedAt.IsZero() {
				t.Fatalf("manual refresh after concurrent CLI removal must not repopulate agyAuth cache, got checkedAt=%v", authCheckedAt)
			}
			afterCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
			if afterCh.GatewayAvailable || afterCh.Bridge == nil || afterCh.Bridge.Status != "agy_missing" {
				t.Fatalf("subsequent config request must remain agy_missing, got %+v", afterCh)
			}
		})
	}
}

func TestAgyRemoveCLIDuringVersionProbeDoesNotPolluteAuthCache(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")

	if err := os.WriteFile(agyPath, []byte("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 1.5.14; else echo gemini-4-carbon; fi\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterPath
		cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
	})
	t.Cleanup(router.Shutdown)

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected warm ready channel, got %+v", ch)
	}

	versionBlockedScript := `#!/bin/sh
if [ "$1" = "--version" ]; then
  : > "$0.started"
  while [ ! -f "$0.release" ]; do /bin/sleep 0.01; done
  echo 1.5.14
else
  echo gemini-4-carbon
fi
`
	if err := os.WriteFile(agyPath, []byte(versionBlockedScript), 0o755); err != nil {
		t.Fatal(err)
	}

	manualCh := make(chan agyAdapterProbe, 1)
	go func() {
		manualCh <- router.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
	}()
	waitForCondition(t, "version probe start", 2*time.Second, func() bool {
		_, err := os.Stat(agyPath + ".started")
		return err == nil
	})

	// 在 --version 阻塞期间移走 CLI，普通配置请求立即失效为 agy_missing。
	if err := os.Rename(agyPath, agyPath+".gone"); err != nil {
		t.Fatal(err)
	}
	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Status != "agy_missing" {
		t.Fatalf("expected immediate agy_missing after removing CLI during --version, got %+v", ch)
	}

	if err := os.WriteFile(agyPath+".release", nil, 0o600); err != nil {
		t.Fatal(err)
	}
	manualProbe := <-manualCh
	if manualProbe.Healthy || manualProbe.Status != "agy_missing" {
		t.Fatalf("manual refresh after CLI removal during --version must stay agy_missing, got %+v", manualProbe)
	}
	router.agyMu.Lock()
	auth := router.agyAuth
	router.agyMu.Unlock()
	if !auth.checkedAt.IsZero() {
		t.Fatalf("removing CLI during --version must leave agyAuth.checkedAt empty, got %+v", auth)
	}

	// 恢复同一 CLI 后，首次配置请求必须重新鉴权并立即恢复 ready。
	if err := os.Rename(agyPath+".gone", agyPath); err != nil {
		t.Fatal(err)
	}
	restoredCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
	if !restoredCh.GatewayAvailable || restoredCh.Bridge == nil || restoredCh.Bridge.Status != "ready" {
		t.Fatalf("restoring CLI after --version removal must recover ready on first config read, got %+v", restoredCh)
	}
}

func TestAgyManualRefreshPreemptsSlowBackgroundProbeAndReportsSignOut(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	if err := os.WriteFile(agyPath, []byte("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 1.5.14; else echo gemini-4-carbon; fi\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterPath
		cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
	})
	t.Cleanup(router.Shutdown)

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected warm ready channel, got %+v", ch)
	}

	// 首次（后台）models 探测通过子进程挂起 15 秒（非 exec，子进程继承 stdout/stderr 管道）；
	// 第二次（手动）models 探测在 150ms 后返回明确登出。
	slowBgThenSignOut := `#!/bin/sh
if [ "$1" = "--version" ]; then echo 1.5.14; exit 0; fi
if [ ! -f "$0.bg_started" ]; then
  : > "$0.bg_started"
  /bin/sleep 15
  exit 0
fi
: > "$0.manual_started"
/bin/sleep 0.15
echo "Please sign in to view available models" >&2
exit 1
`
	if err := os.WriteFile(agyPath, []byte(slowBgThenSignOut), 0o755); err != nil {
		t.Fatal(err)
	}
	staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
	router.agyMu.Lock()
	router.agyProbe.CheckedAt = staleAt
	router.agyAuth.checkedAt = staleAt
	router.agyMu.Unlock()

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected stale ready channel while starting background refresh, got %+v", ch)
	}
	waitForCondition(t, "slow background models probe start", 3*time.Second, func() bool {
		_, err := os.Stat(agyPath + ".bg_started")
		return err == nil
	})

	start := time.Now()
	rec := httptest.NewRecorder()
	req := authedRequest(t, http.MethodGet, "/api/runtime/status?refresh=wait", nil)
	req.RemoteAddr = "127.0.0.1:44123"
	handler.ServeHTTP(rec, req)
	elapsed := time.Since(start)
	if rec.Code != http.StatusOK {
		t.Fatalf("manual runtime status failed: status=%d body=%s", rec.Code, rec.Body.String())
	}
	if elapsed > 4*time.Second {
		t.Fatalf("manual refresh waited on slow background probe instead of preempting it: elapsed=%s", elapsed)
	}
	var resp runtimeStatusResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode runtime status: %v", err)
	}
	var agyStatus *runtimeAccountStatus
	for i := range resp.Runtimes {
		if resp.Runtimes[i].ID == appServerRuntimeAgyID {
			agyStatus = &resp.Runtimes[i]
			break
		}
	}
	if agyStatus == nil || agyStatus.State != runtimeStateSignedOut || agyStatus.Reason != "agy_signed_out" {
		t.Fatalf("manual refresh must preempt background probe and report agy_signed_out, got %+v", agyStatus)
	}
	if _, err := os.Stat(agyPath + ".manual_started"); err != nil {
		t.Fatalf("expected manual models probe to execute after preempting background probe: %v", err)
	}
	afterCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
	if afterCh.GatewayAvailable || afterCh.Bridge == nil || afterCh.Bridge.Status != "agy_signed_out" {
		t.Fatalf("subsequent config request must reflect agy_signed_out, got %+v", afterCh)
	}
}

func TestAgyShutdownCancelsBackgroundProbeBeforeWaitingWorkers(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	if err := os.WriteFile(agyPath, []byte("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 1.5.14; else echo gemini-4-carbon; fi\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterPath
		cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
	})

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected warm ready channel, got %+v", ch)
	}

	slowScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo 1.5.14; exit 0; fi
: > "$0.bg_started"
exec /bin/sleep 10
`
	if err := os.WriteFile(agyPath, []byte(slowScript), 0o755); err != nil {
		t.Fatal(err)
	}
	staleAt := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
	router.agyMu.Lock()
	router.agyProbe.CheckedAt = staleAt
	router.agyAuth.checkedAt = staleAt
	router.agyMu.Unlock()

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected stale ready channel, got %+v", ch)
	}
	waitForCondition(t, "background probe start", 3*time.Second, func() bool {
		_, err := os.Stat(agyPath + ".bg_started")
		return err == nil
	})

	// 并发触发 pairing worker（它不会取消后台刷新，而是阻塞在 agyInspectMu 上）和 manual runtime worker，
	// 验证 Shutdown 先取消后台刷新再等待 worker，不会阻塞等待 10 秒后台查询。
	pairingDone := make(chan struct{})
	go func() {
		defer close(pairingDone)
		_ = router.pairingStatus.Refresh(t.Context())
	}()
	manualDone := make(chan struct{})
	go func() {
		defer close(manualDone)
		rec := httptest.NewRecorder()
		req := authedRequest(t, http.MethodGet, "/api/runtime/status?refresh=wait", nil)
		req.RemoteAddr = "127.0.0.1:44123"
		handler.ServeHTTP(rec, req)
	}()

	// 等待至少一个 worker 占有 slot 后调用 Shutdown。
	agyIndex := -1
	for i, row := range router.runtimeStatusPlaceholder().Runtimes {
		if row.ID == appServerRuntimeAgyID {
			agyIndex = i
			break
		}
	}
	if agyIndex < 0 {
		t.Fatal("missing agy row in runtimeStatusPlaceholder")
	}
	waitForCondition(t, "runtime agy worker active", 2*time.Second, func() bool {
		slot := &router.runtimeWorkers.slots[agyIndex]
		if !slot.TryLock() {
			return true
		}
		slot.Unlock()
		return false
	})

	start := time.Now()
	router.Shutdown()
	elapsed := time.Since(start)
	<-manualDone
	<-pairingDone
	if elapsed > 2*time.Second {
		t.Fatalf("Router.Shutdown blocked waiting for slow background agy probe: elapsed=%s", elapsed)
	}
}

func TestAgyBackgroundRefreshOverallDeadlinePublishesUnknownDiagnostic(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	oldAuthTimeout := agyAuthProbeTimeout
	oldOverhead := agyBackgroundRefreshOverhead
	agyAuthProbeTimeout = 450 * time.Millisecond
	agyBackgroundRefreshOverhead = 250 * time.Millisecond
	t.Cleanup(func() {
		agyAuthProbeTimeout = oldAuthTimeout
		agyBackgroundRefreshOverhead = oldOverhead
	})

	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	slowMarker := filepath.Join(dir, "slow")
	modelsStarted := filepath.Join(dir, "models.started")

	// 开启 slowMarker 后：--version 耗时 350ms，随后 models 挂起。
	// 外层总预算 700ms 先于 models 自身 450ms（350+450=800ms）到期。
	script := `#!/bin/sh
if [ "$1" = "--version" ]; then
  if [ -f "` + slowMarker + `" ]; then /bin/sleep 0.35; fi
  echo 1.5.14
  exit 0
fi
if [ -f "` + slowMarker + `" ]; then
  : > "` + modelsStarted + `"
  /bin/sleep 5
  exit 0
fi
echo gemini-4-carbon
exit 0
`
	if err := os.WriteFile(agyPath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterPath
		cfg.Agy.Env = map[string]string{"PATH": dir, agybridge.AgyBinaryEnvKey: agyPath}
	})
	t.Cleanup(router.Shutdown)

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected warm ready channel, got %+v", ch)
	}
	if err := os.WriteFile(slowMarker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	expired := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
	router.agyMu.Lock()
	router.agyProbe.CheckedAt = expired
	router.agyAuth.checkedAt = expired
	router.agyMu.Unlock()

	if ch := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID); !ch.GatewayAvailable {
		t.Fatalf("expected stale ready channel on trigger request, got %+v", ch)
	}
	waitForCondition(t, "background models start", 3*time.Second, func() bool {
		_, err := os.Stat(modelsStarted)
		return err == nil
	})
	waitForCondition(t, "background overall deadline completion", 3*time.Second, func() bool {
		router.agyMu.Lock()
		defer router.agyMu.Unlock()
		return !router.agyBgRefreshRunning
	})

	snap := router.agyAdapterProbeSnapshot()
	if snap.Healthy || snap.Status != "agy_auth_unknown" || !snap.CheckedAt.After(expired) {
		t.Fatalf("background overall deadline must publish agy_auth_unknown instead of keeping stale ready, got %+v", snap)
	}
	afterCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
	if afterCh.GatewayAvailable || afterCh.Bridge == nil || afterCh.Bridge.Status != "agy_auth_unknown" {
		t.Fatalf("subsequent config request must reflect agy_auth_unknown after background deadline, got %+v", afterCh)
	}
}

func TestClaudeConcurrentColdConfigSharesSingleVersionCheck(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	callsFile := filepath.Join(dir, "claude.calls")
	bridgePath := filepath.Join(dir, "fake-claude-bridge")
	script := `#!/bin/sh
if [ "$1" = "--version" ]; then
  echo version >> "` + callsFile + `"
  /bin/sleep 0.35
  echo "alleycat-claude-bridge ` + claudebridge.MinimumVersion + `"
  exit 0
fi
exit 0
`
	if err := os.WriteFile(bridgePath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Claude.Enabled = true
		cfg.Claude.BridgeBin = bridgePath
		configureTestClaudeCLI(t, &cfg.Claude)
	})
	t.Cleanup(router.Shutdown)

	const callers = 4
	start := make(chan struct{})
	var wg sync.WaitGroup
	channels := make([]appServerChannel, callers)
	for i := range callers {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			channels[idx] = fetchAppServerConfigChannel(t, handler, appServerRuntimeClaudeID)
		}(i)
	}
	close(start)
	wg.Wait()

	for i, ch := range channels {
		if !ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Status != "ready" {
			t.Fatalf("caller %d expected ready claude channel, got %+v", i, ch)
		}
	}
	callsRaw, err := os.ReadFile(callsFile)
	if err != nil {
		t.Fatal(err)
	}
	if count := strings.Count(string(callsRaw), "version\n"); count != 1 {
		t.Fatalf("concurrent cold config must share a single claude version check, got %d (%q)", count, string(callsRaw))
	}

	// 显式强制刷新仍必须执行新的探测，不跳过未过期缓存。
	forced := router.refreshClaudeBridgeProbe(false)
	if !forced.Healthy || forced.Status != "ready" {
		t.Fatalf("explicit forced refresh expected ready, got %+v", forced)
	}
	callsAfterForce, err := os.ReadFile(callsFile)
	if err != nil {
		t.Fatal(err)
	}
	if count := strings.Count(string(callsAfterForce), "version\n"); count != 2 {
		t.Fatalf("explicit refreshClaudeBridgeProbe must force a new version check, got %d (%q)", count, string(callsAfterForce))
	}
}

func TestAgyBackgroundRefreshRediscoveryDeadlinePublishesUnknownForNewGeneration(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	oldAuthTimeout := agyAuthProbeTimeout
	oldOverhead := agyBackgroundRefreshOverhead
	agyAuthProbeTimeout = 450 * time.Millisecond
	agyBackgroundRefreshOverhead = 250 * time.Millisecond
	t.Cleanup(func() {
		agyAuthProbeTimeout = oldAuthTimeout
		agyBackgroundRefreshOverhead = oldOverhead
	})
	t.Setenv(agybridge.AgyBinaryEnvKey, "")

	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	slowMarker := filepath.Join(dir, "slow")
	modelsStarted := filepath.Join(dir, "models.started")

	var dirs []string
	allowed := map[string]bool{}
	var upgradedPath string
	for i := range 2 {
		d := t.TempDir()
		path := filepath.Join(d, "agy")
		dirs = append(dirs, d)
		allowed[path] = true
		if i == 1 {
			upgradedPath = path
			if err := os.WriteFile(path+".upgraded", nil, 0o600); err != nil {
				t.Fatal(err)
			}
		}
		script := `#!/bin/sh
if [ "$1" = "--version" ]; then
  if [ -f "` + slowMarker + `" ]; then
    /bin/sleep 0.2
    if [ -f "$0.upgraded" ]; then echo 1.5.15; exit 0; fi
  fi
  echo 1.5.14
  exit 0
fi
if [ -f "` + slowMarker + `" ]; then
  : > "` + modelsStarted + `"
  /bin/sleep 5
  exit 0
fi
echo gemini-4-carbon
exit 0
`
		if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}

	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterPath
		cfg.Agy.Env = map[string]string{"PATH": strings.Join(dirs, string(os.PathListSeparator))}
	})
	t.Cleanup(router.Shutdown)

	discovery := setup.NewRuntimeDiscovery()
	discovery.Home = ""
	discovery.LookPath = func(p string, _ []string) (string, error) {
		if allowed[p] {
			return p, nil
		}
		return "", os.ErrNotExist
	}

	warm := router.currentAgyAdapterProbeWithDiscovery(discovery)
	if !warm.Healthy || warm.generation == 0 {
		t.Fatalf("expected warm healthy probe with positive generation, got %+v", warm)
	}

	if err := os.WriteFile(slowMarker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	expired := time.Now().UTC().Add(-agyAuthSignedInCacheTTL - time.Minute)
	router.agyMu.Lock()
	router.agyProbe.CheckedAt = expired
	router.agyAuth.checkedAt = expired
	router.agyMu.Unlock()

	if stale := router.currentAgyAdapterProbeWithDiscovery(discovery); !stale.Healthy {
		t.Fatalf("expected stale healthy probe while triggering background refresh, got %+v", stale)
	}
	waitForCondition(t, "rediscovered CLI models start", 3*time.Second, func() bool {
		_, err := os.Stat(modelsStarted)
		return err == nil
	})
	waitForCondition(t, "rediscovery background deadline completion", 3*time.Second, func() bool {
		router.agyMu.Lock()
		defer router.agyMu.Unlock()
		return !router.agyBgRefreshRunning
	})

	snap := router.agyAdapterProbeSnapshot()
	router.agyMu.Lock()
	auth := router.agyAuth
	router.agyMu.Unlock()
	if snap.Healthy || snap.Status != "agy_auth_unknown" {
		t.Fatalf("rediscovery background deadline must publish agy_auth_unknown, got %+v", snap)
	}
	if snap.cliPath != upgradedPath || snap.account != auth.account || snap.generation != auth.generation || snap.generation <= warm.generation {
		t.Fatalf("timed-out probe must stay aligned with newly discovered CLI and generation: snap=%+v auth=%+v warmGen=%d", snap, auth, warm.generation)
	}

	// 停止后台调度后通过只读 HTTP 验证最新配置响应不会漏报为 ready。
	router.cancelAgyBackgroundRefreshForShutdown()
	afterCh := fetchAppServerConfigChannel(t, handler, appServerRuntimeAgyID)
	if afterCh.GatewayAvailable || afterCh.Bridge == nil || afterCh.Bridge.Status != "agy_auth_unknown" {
		t.Fatalf("config after rediscovery background deadline must report agy_auth_unknown, got %+v", afterCh)
	}
}

func TestClaudeSlowColdProbeBeyondTTLSharedByConcurrentWaiters(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	callsFile := filepath.Join(dir, "claude.calls")
	bridgePath := filepath.Join(dir, "fake-claude-bridge")
	// 总耗时约 5.2s（超过 5s claudeBridgeProbeCacheTTL），但单步均在各自时限内完成。
	script := `#!/bin/sh
if [ "$1" = "--version" ]; then
  echo version >> "` + callsFile + `"
  /bin/sleep 0.3
  echo "mimi-claude-adapter ` + claudebridge.MinimumVersion + `"
  exit 0
fi
if [ "$1" = "--capabilities" ]; then
  /bin/sleep 4.9
  echo '{"methods":["initialize"]}'
  exit 0
fi
exit 1
`
	if err := os.WriteFile(bridgePath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, router := appServerGatewayRouterFixtureWithRouter(t, upstreamURL, func(cfg *config.Config) {
		cfg.Claude.Enabled = true
		cfg.Claude.BridgeBin = bridgePath
		configureTestClaudeCLI(t, &cfg.Claude)
	})
	t.Cleanup(router.Shutdown)

	const callers = 3
	start := make(chan struct{})
	var wg sync.WaitGroup
	channels := make([]appServerChannel, callers)
	for i := range callers {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			channels[idx] = fetchAppServerConfigChannel(t, handler, appServerRuntimeClaudeID)
		}(i)
	}
	begin := time.Now()
	close(start)
	wg.Wait()
	elapsed := time.Since(begin)

	for i, ch := range channels {
		if !ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Status != "ready" {
			t.Fatalf("caller %d expected ready claude channel, got %+v", i, ch)
		}
	}
	if elapsed > 9*time.Second {
		t.Fatalf("concurrent cold callers serialized instead of sharing slow claude probe: elapsed=%s", elapsed)
	}
	callsRaw, err := os.ReadFile(callsFile)
	if err != nil {
		t.Fatal(err)
	}
	if count := strings.Count(string(callsRaw), "version\n"); count != 1 {
		t.Fatalf("concurrent cold callers beyond TTL must share a single claude probe, got %d (%q)", count, string(callsRaw))
	}
}

// 缓存命中后的文件检查不占用 agyInspectMu。慢文件系统可能在手动复查发布后
// 才把原 CLI 的缺失送回来，即便同一路径恢复、账户代次未变也不能覆盖新结果。
func TestAgyLateMissingLookupPreservesNewProbe(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	t.Setenv(agybridge.AgyBinaryEnvKey, "")
	for _, tc := range []struct {
		name   string
		move   bool
		during string
	}{
		{name: "rediscovered_cli", move: true},
		{name: "restored_same_path"},
		{name: "restored_during_version", during: "--version"},
		{name: "restored_during_auth", during: "models"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dirA, dirB := t.TempDir(), t.TempDir()
			a, b := filepath.Join(dirA, "agy"), filepath.Join(dirB, "agy")
			script := "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 1.5.14; else echo fake-model; fi\n"
			if err := os.WriteFile(a, []byte(script), 0o700); err != nil {
				t.Fatal(err)
			}
			r := &Router{cfg: config.Config{Agy: config.AgyConfig{
				Enabled:    true,
				AdapterBin: writeFakeAgyAdapterScript(t, t.TempDir()),
				Env:        map[string]string{"PATH": dirA + string(os.PathListSeparator) + dirB},
			}}}
			discovery := setup.NewRuntimeDiscovery()
			discovery.Home = ""
			discovery.LookPath = func(path string, _ []string) (string, error) {
				if path != a && path != b {
					return "", os.ErrNotExist
				}
				_, err := os.Stat(path)
				return path, err
			}
			warm := r.currentAgyAdapterProbeWithDiscovery(discovery)
			if !warm.Healthy || warm.cliPath != a {
				t.Fatalf("initial probe did not select first CLI: %s", warm.Status)
			}
			if err := os.Rename(a, a+".gone"); err != nil {
				t.Fatal(err)
			}

			observed, release := make(chan struct{}), make(chan struct{})
			late := discovery
			late.LookPath = func(path string, env []string) (string, error) {
				resolved, err := discovery.LookPath(path, env)
				if path == a && os.IsNotExist(err) {
					close(observed)
					select {
					case <-release:
					case <-t.Context().Done():
					}
				}
				return resolved, err
			}
			done := make(chan agyAdapterProbe, 1)
			go func() { done <- r.currentAgyAdapterProbeWithDiscovery(late) }()
			select {
			case <-observed:
			case <-time.After(3 * time.Second):
				t.Fatal("cached lookup did not observe missing CLI")
			}

			restored := a
			if tc.move {
				restored = b
			}
			if err := os.Rename(a+".gone", restored); err != nil {
				t.Fatal(err)
			}
			if tc.during != "" {
				// 恢复同一路径并暂缓新复查，令旧缺失结果在它发布前到达。
				paused := "#!/bin/sh\nif [ \"$1\" = " + tc.during + " ]; then\n" +
					"  : > \"$0.started\"\n  while [ ! -f \"$0.release\" ]; do /bin/sleep 0.02; done\nfi\n" + script
				if err := os.WriteFile(a, []byte(paused), 0o700); err != nil {
					t.Fatal(err)
				}
				manual := make(chan agyAdapterProbe, 1)
				go func() { manual <- r.currentAgyAdapterProbeFor(t.Context(), discovery, agyProbeManual) }()
				waitForCondition(t, "manual recheck start", 3*time.Second, func() bool {
					_, err := os.Stat(a + ".started")
					return err == nil
				})
				close(release)
				old := waitAgyProbeResult(t, done)
				if err := os.WriteFile(a+".release", nil, 0o600); err != nil {
					t.Fatal(err)
				}
				fresh := waitAgyProbeResult(t, manual)
				if !old.Healthy || !fresh.Healthy || !r.agyAdapterProbeSnapshot().Healthy {
					t.Fatalf("late result interrupted recovery: old=%s manual=%s", old.Status, fresh.Status)
				}
				return
			}
			fresh := r.currentAgyAdapterProbeFor(t.Context(), discovery, agyProbeManual)
			if !fresh.Healthy || fresh.cliPath != restored || (fresh.generation != warm.generation) != tc.move {
				t.Fatalf("manual refresh selected unexpected CLI or generation: %s", fresh.Status)
			}
			quota := &runtimeRateLimits{}
			r.agyMu.Lock()
			r.agyRuntimeQuota, r.agyRuntimeQuotaCheckedAt = quota, fresh.CheckedAt
			auth, epoch := r.agyAuth, r.agyMissingEpoch
			r.agyMu.Unlock()
			close(release)
			got := waitAgyProbeResult(t, done)
			cached := r.agyAdapterProbeSnapshot()
			if got.Status != "ready" || got.cliPath != restored || !cached.Healthy || cached.cliPath != restored {
				t.Fatalf("late result overwrote manual refresh: returned=%s cached=%s", got.Status, cached.Status)
			}
			r.agyMu.Lock()
			defer r.agyMu.Unlock()
			if r.agyMissingEpoch != epoch || r.agyAuth != auth || r.agyRuntimeQuota != quota || r.agyRuntimeQuotaCheckedAt != fresh.CheckedAt {
				t.Fatal("late result invalidated newer account or quota")
			}
		})
	}
}

// 新 CLI 已经进入账户探测，但探测结果还未发布。旧路径确实缺失，调用方应立即
// 看见不可用，同时不能撤销另一路径的在途认证或阻止它提交。
func TestAgyOldPathRemovalDuringRediscoveryPreservesNewAccount(t *testing.T) {
	t.Setenv(agybridge.AgyBinaryEnvKey, "")
	r := &Router{cfg: config.Config{Agy: config.AgyConfig{Enabled: true}}}
	configKey := agyAccountConfigKey(r.cfg.Agy, agybridge.BuildEnv(r.cfg.Agy.Env))
	a := agyAccountKey{path: filepath.Join(t.TempDir(), "agy"), config: configKey}
	b := agyAccountKey{path: filepath.Join(t.TempDir(), "agy"), config: configKey}
	r.resetAgyAuthLocked(a)
	r.setAgyAdapterProbe(agyAdapterProbe{
		account: a, cliPath: a.path, generation: r.agyAuth.generation, Status: "ready", Healthy: true,
	})
	epoch := r.agyMissingEpochSnapshot()
	r.resetAgyAuthLocked(b)
	r.agyAuth.state = agybridge.AgyAuthSignedIn
	r.agyAuth.checkedAt = time.Now()
	newAuth := r.agyAuth
	missing := r.currentAgyAdapterProbe()
	if missing.Status != "agy_missing" || missing.Healthy {
		t.Fatalf("expected immediate invalidation of the old path, got %s", missing.Status)
	}
	published := r.setAgyAdapterProbeIfEpoch(agyAdapterProbe{
		account: b, cliPath: b.path, generation: newAuth.generation, Status: "ready", Healthy: true,
	}, epoch, true)
	if !published.Healthy || published.cliPath != b.path || r.agyAuth != newAuth {
		t.Fatalf("old CLI disappearance invalidated the next account: %s", published.Status)
	}
}

func waitAgyProbeResult(t *testing.T, done <-chan agyAdapterProbe) agyAdapterProbe {
	t.Helper()
	select {
	case probe := <-done:
		return probe
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for AGY probe")
		return agyAdapterProbe{}
	}
}

// --version 成功不保证进程退出后入口仍存在。无需等待下一次查询才能撤销旧登录结果。
func TestAgyManualRefreshDetectsRemovalAtVersionExit(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	cli := filepath.Join(dir, "agy")
	t.Setenv(agybridge.AgyBinaryEnvKey, cli)
	r := &Router{cfg: config.Config{Agy: config.AgyConfig{
		Enabled: true, AdapterBin: writeFakeAgyAdapterScript(t, dir),
	}}}
	writeCLI := func(body string) {
		t.Helper()
		if err := os.WriteFile(cli, []byte("#!/bin/sh\n"+body), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	writeCLI("if [ \"$1\" = --version ]; then echo 1.5.14; else echo fake-model; fi\n")
	if !r.currentAgyAdapterProbe().Healthy {
		t.Fatal("warm-up must sign in")
	}
	writeCLI("/bin/mv \"$0\" \"$0.gone\" || exit 1\necho 1.5.14\n")
	manual := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
	if manual.Status != "agy_missing" || manual.Healthy || !r.agyAuth.checkedAt.IsZero() {
		t.Fatalf("version-only success left stale credentials or status: %s", manual.Status)
	}
	writeCLI("if [ \"$1\" = --version ]; then echo 1.5.14; exit 0; fi\necho 'Please sign in' >&2\nexit 1\n")
	if restored := r.currentAgyAdapterProbe(); restored.Status != "agy_signed_out" {
		t.Fatalf("restored CLI must be rechecked immediately: %s", restored.Status)
	}
}
