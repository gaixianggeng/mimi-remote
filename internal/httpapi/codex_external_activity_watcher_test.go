package httpapi

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/appserver"
	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
	"github.com/gorilla/websocket"
	_ "modernc.org/sqlite"
)

type mutableStubWriterLocks struct {
	mu        sync.Mutex
	codexHome string
	held      map[string]struct{}
	known     bool
}

func (s *mutableStubWriterLocks) HeldThreads(ids []string) (map[string]struct{}, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[string]struct{}{}
	for _, id := range ids {
		if _, ok := s.held[id]; ok {
			out[id] = struct{}{}
		}
	}
	return out, s.known
}

func (s *mutableStubWriterLocks) CodexHome() string {
	return s.codexHome
}

func (s *mutableStubWriterLocks) setState(held []string, known bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held = map[string]struct{}{}
	for _, id := range held {
		s.held[id] = struct{}{}
	}
	s.known = known
}

func newTestCodexExternalWatcher(
	t *testing.T,
	locks gatewayWriterLockInspector,
	allowedIDs ...string,
) (*appServerGatewayPolicy, *codexExternalActivityWatcher, *[][]byte, *time.Time) {
	t.Helper()
	now := time.Date(2026, 12, 4, 10, 0, 0, 0, time.UTC)
	router := &Router{codexWriterLocks: locks}
	policy := newAppServerGatewayPolicy(router, "codex")
	policy.nowFunc = func() time.Time { return now }
	for _, id := range allowedIDs {
		policy.allowedThreads[id] = appServerGatewayAllowedThread{
			id:        id,
			runtimeID: "codex",
			cwd:       "/tmp/project",
			scopeID:   "scope-1",
		}
	}
	var emitted [][]byte
	var mu sync.Mutex
	watcher := newCodexExternalActivityWatcher(context.Background(), policy, locks, func(payload []byte) {
		mu.Lock()
		emitted = append(emitted, append([]byte(nil), payload...))
		mu.Unlock()
	})
	watcher.nowFunc = func() time.Time { return now }
	// 测试通过显式 pollOnce() 推进，避免后台定时协程与手动时钟竞态。
	watcher.pollInterval = 0
	policy.codexExternalWatcher = watcher
	t.Cleanup(func() { policy.close() })
	return policy, watcher, &emitted, &now
}

func decodeCodexNotification(t *testing.T, payload []byte) map[string]any {
	t.Helper()
	var frame struct {
		Method string         `json:"method"`
		Params map[string]any `json:"params"`
	}
	if err := json.Unmarshal(payload, &frame); err != nil {
		t.Fatalf("unmarshal frame: %v", err)
	}
	if frame.Method != "thread/status/changed" {
		t.Fatalf("unexpected method=%q", frame.Method)
	}
	return frame.Params
}

func assertNoSensitiveFieldsInCodexFrame(t *testing.T, payload []byte, rolloutPath string) {
	t.Helper()
	raw := string(payload)
	if rolloutPath != "" && strings.Contains(raw, rolloutPath) {
		t.Fatalf("合成通知泄露本机 rollout 路径：%s", raw)
	}
	params := decodeCodexNotification(t, payload)
	status, _ := params["status"].(map[string]any)
	if status["type"] != "notLoaded" {
		t.Fatalf("Codex 合成通知 status 必须固定为 notLoaded，got=%v", status)
	}
	if _, exists := params["canAcceptDirectInput"]; exists {
		t.Fatalf("Codex 合成通知不应带 canAcceptDirectInput：%s", raw)
	}
	if _, exists := params["claudeOwner"]; exists {
		t.Fatalf("Codex 合成通知不应带 claudeOwner：%s", raw)
	}
}

func TestCodexExternalWatcherStaticHeldIsIdleNoSpuriousEmit(t *testing.T) {
	dir := t.TempDir()
	rollout := filepath.Join(dir, "rollout-thr-static.jsonl")
	if err := os.WriteFile(rollout, []byte("{\"type\":\"event\"}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	locks := &mutableStubWriterLocks{held: map[string]struct{}{"thr-static": {}}, known: true}
	policy, watcher, emitted, now := newTestCodexExternalWatcher(t, locks, "thr-static")
	oldMod := now.Add(-5 * time.Minute)
	if err := os.Chtimes(rollout, oldMod, oldMod); err != nil {
		t.Fatal(err)
	}

	readResp := []byte(`{"id":1,"result":{"thread":{"id":"thr-static","status":{"type":"notLoaded"},"path":` + jsonString(rollout) + `}}}`)
	rewritten := policy.observeCodexThreadReadWriterHolder(readResp, "thr-static")
	var decoded struct {
		Result struct {
			Thread map[string]any `json:"thread"`
		} `json:"result"`
	}
	if err := json.Unmarshal(rewritten, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded.Result.Thread["writerHeldElsewhere"] != true {
		t.Fatalf("thread/read 应标 writerHeldElsewhere=true：%v", decoded.Result.Thread)
	}
	if decoded.Result.Thread["externalActivity"] != externalActivityIdle {
		t.Fatalf("静态占锁初始应为 idle：%v", decoded.Result.Thread)
	}
	rev, _ := decoded.Result.Thread["transcriptRevision"].(string)
	if !strings.HasPrefix(rev, "v1:") || strings.Contains(rev, rollout) {
		t.Fatalf("transcriptRevision 格式不合法或泄露路径：%q", rev)
	}

	for range 4 {
		*now = now.Add(3 * time.Second)
		watcher.pollOnce()
	}
	if len(*emitted) != 0 {
		t.Fatalf("静态占锁无增长不应误报或刷通知，got=%d", len(*emitted))
	}
}

func TestCodexExternalWatcherRecentMtimeInitiallyBusyThenSettlesIdle(t *testing.T) {
	dir := t.TempDir()
	rollout := filepath.Join(dir, "rollout-thr-busy.jsonl")
	if err := os.WriteFile(rollout, []byte("{\"step\":1}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	locks := &mutableStubWriterLocks{held: map[string]struct{}{"thr-busy": {}}, known: true}
	policy, watcher, emitted, now := newTestCodexExternalWatcher(t, locks, "thr-busy")
	recentMod := now.Add(-3 * time.Second)
	if err := os.Chtimes(rollout, recentMod, recentMod); err != nil {
		t.Fatal(err)
	}

	readResp := []byte(`{"id":2,"result":{"thread":{"id":"thr-busy","status":{"type":"notLoaded"},"path":` + jsonString(rollout) + `}}}`)
	rewritten := policy.observeCodexThreadReadWriterHolder(readResp, "thr-busy")
	var decoded struct {
		Result struct {
			Thread map[string]any `json:"thread"`
		} `json:"result"`
	}
	if err := json.Unmarshal(rewritten, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded.Result.Thread["externalActivity"] != externalActivityBusy {
		t.Fatalf("刚写入的 rollout 初始应为 busy：%v", decoded.Result.Thread)
	}

	// 10s 内保持 busy，不回落 idle。
	*now = now.Add(5 * time.Second)
	watcher.pollOnce()
	if len(*emitted) != 0 {
		t.Fatalf("busy 未超 15s 不应提前回落：%d", len(*emitted))
	}

	// 超过 15s 无新增长，回落 idle。
	*now = now.Add(15 * time.Second)
	watcher.pollOnce()
	if len(*emitted) != 1 {
		t.Fatalf("超时回落应发 1 条 idle 通知，got=%d", len(*emitted))
	}
	assertNoSensitiveFieldsInCodexFrame(t, (*emitted)[0], rollout)
	params := decodeCodexNotification(t, (*emitted)[0])
	if params["writerHeldElsewhere"] != true || params["externalActivity"] != externalActivityIdle || params["externalSyncReason"] != externalSyncOwnership {
		t.Fatalf("回落通知字段不符：%v", params)
	}
}

func TestCodexExternalWatcherRolloutGrowthThrottledAndLockRelease(t *testing.T) {
	dir := t.TempDir()
	rollout := filepath.Join(dir, "rollout-thr-grow.jsonl")
	if err := os.WriteFile(rollout, []byte("line-1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	locks := &mutableStubWriterLocks{held: map[string]struct{}{"thr-grow": {}}, known: true}
	policy, watcher, emitted, now := newTestCodexExternalWatcher(t, locks, "thr-grow")
	oldMod := now.Add(-2 * time.Minute)
	if err := os.Chtimes(rollout, oldMod, oldMod); err != nil {
		t.Fatal(err)
	}

	readResp := []byte(`{"id":3,"result":{"thread":{"id":"thr-grow","status":{"type":"notLoaded"},"path":` + jsonString(rollout) + `}}}`)
	policy.observeCodexThreadReadWriterHolder(readResp, "thr-grow")

	// 1) rollout 增长 -> 立即推 transcript_growth + busy。
	*now = now.Add(2 * time.Second)
	if err := os.WriteFile(rollout, []byte("line-1\nline-2-more-content\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(rollout, *now, *now); err != nil {
		t.Fatal(err)
	}
	watcher.pollOnce()
	if len(*emitted) != 1 {
		t.Fatalf("首次增长应立即推送 1 条，got=%d", len(*emitted))
	}
	assertNoSensitiveFieldsInCodexFrame(t, (*emitted)[0], rollout)
	p1 := decodeCodexNotification(t, (*emitted)[0])
	if p1["externalActivity"] != externalActivityBusy || p1["externalSyncReason"] != externalSyncGrowth || p1["writerHeldElsewhere"] != true {
		t.Fatalf("首次增长字段不符：%v", p1)
	}

	// 2) 节流窗口内（500ms）再写一次 -> 不立刻推送，过 2s 后自动补发最新 revision。
	*now = now.Add(500 * time.Millisecond)
	if err := os.WriteFile(rollout, []byte("line-1\nline-2-more-content\nline-3-throttled\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(rollout, *now, *now); err != nil {
		t.Fatal(err)
	}
	watcher.pollOnce()
	if len(*emitted) != 1 {
		t.Fatalf("节流窗口内不应立即推送，got=%d", len(*emitted))
	}
	*now = now.Add(2 * time.Second)
	watcher.pollOnce()
	if len(*emitted) != 2 {
		t.Fatalf("节流窗口过后应补发最新增长，got=%d", len(*emitted))
	}
	p2 := decodeCodexNotification(t, (*emitted)[1])
	if p2["transcriptRevision"] == p1["transcriptRevision"] {
		t.Fatalf("补发 revision 应前进：p1=%v p2=%v", p1["transcriptRevision"], p2["transcriptRevision"])
	}

	// 3) 锁状态未知（known=false）-> 不误报 released。
	locks.setState(nil, false)
	*now = now.Add(2 * time.Second)
	watcher.pollOnce()
	if len(*emitted) != 2 || watcher.watchedCount() != 1 {
		t.Fatalf("known=false 时不得误报释放或停监听：emitted=%d watched=%d", len(*emitted), watcher.watchedCount())
	}

	// 4) 锁确认释放（known=true 且不在 held）-> 推 released 并停监听。
	locks.setState(nil, true)
	*now = now.Add(2 * time.Second)
	watcher.pollOnce()
	if len(*emitted) != 3 {
		t.Fatalf("释放时应发 1 条 released 通知，got=%d", len(*emitted))
	}
	assertNoSensitiveFieldsInCodexFrame(t, (*emitted)[2], rollout)
	p3 := decodeCodexNotification(t, (*emitted)[2])
	if p3["writerHeldElsewhere"] != false || p3["externalActivity"] != externalActivityIdle || p3["externalSyncReason"] != externalSyncReleased {
		t.Fatalf("释放通知字段不符：%v", p3)
	}
	if watcher.watchedCount() != 0 {
		t.Fatalf("释放后必须停止监听，watched=%d", watcher.watchedCount())
	}
}

func TestCodexExternalWatcherSharedLoadedAndLifecycleCleanup(t *testing.T) {
	dir := t.TempDir()
	rollout := filepath.Join(dir, "rollout-shared.jsonl")
	if err := os.WriteFile(rollout, []byte("hello\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	locks := &mutableStubWriterLocks{held: map[string]struct{}{"thr-shared": {}, "thr-a": {}, "thr-b": {}}, known: true}
	policy, watcher, emitted, _ := newTestCodexExternalWatcher(t, locks, "thr-shared", "thr-a", "thr-b")

	// 共享 App Server 已加载会话（status=idle）：不得登记监听。
	loadedResp := []byte(`{"id":4,"result":{"thread":{"id":"thr-shared","status":{"type":"idle"},"path":` + jsonString(rollout) + `,"writerHeldElsewhere":true,"externalActivity":"busy"}}}`)
	rewritten := policy.observeCodexThreadReadWriterHolder(loadedResp, "thr-shared")
	var decoded struct {
		Result struct {
			Thread map[string]any `json:"thread"`
		} `json:"result"`
	}
	if err := json.Unmarshal(rewritten, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded.Result.Thread["writerHeldElsewhere"] != false {
		t.Fatalf("共享已加载会话应标 writerHeldElsewhere=false：%v", decoded.Result.Thread)
	}
	if _, exists := decoded.Result.Thread["externalActivity"]; exists {
		t.Fatalf("共享已加载会话不得保留外部活跃字段：%v", decoded.Result.Thread)
	}
	if watcher.watchedCount() != 0 {
		t.Fatalf("共享已加载会话不得登记监听，watched=%d", watcher.watchedCount())
	}

	// 登记 thr-a 后收到共享 App Server 原生 turn/started -> 立即停止外部监听。
	policy.observeCodexThreadReadWriterHolder([]byte(`{"id":5,"result":{"thread":{"id":"thr-a","status":{"type":"notLoaded"},"path":`+jsonString(rollout)+`}}}`), "thr-a")
	if watcher.watchedCount() != 1 {
		t.Fatalf("expected 1 watched, got %d", watcher.watchedCount())
	}
	policy.observeCodexExternalWatchNotification(&appServerGatewayFrame{
		Method: "turn/started",
		Params: json.RawMessage(`{"threadId":"thr-a","turn":{"id":"turn-1"}}`),
	})
	if watcher.watchedCount() != 0 {
		t.Fatalf("原生 turn/started 后应立即停止外部监听，watched=%d", watcher.watchedCount())
	}

	// 登记 thr-b 后客户端 thread/unsubscribe 或 broker detach(Clear) 均立即清理。
	policy.observeCodexThreadReadWriterHolder([]byte(`{"id":6,"result":{"thread":{"id":"thr-b","status":{"type":"notLoaded"},"path":`+jsonString(rollout)+`}}}`), "thr-b")
	policy.observeCodexClientThreadWatch("thread/unsubscribe", map[string]any{"threadId": "thr-b"})
	if watcher.watchedCount() != 0 {
		t.Fatalf("thread/unsubscribe 后应停止监听，watched=%d", watcher.watchedCount())
	}

	policy.observeCodexThreadReadWriterHolder([]byte(`{"id":7,"result":{"thread":{"id":"thr-b","status":{"type":"notLoaded"},"path":`+jsonString(rollout)+`}}}`), "thr-b")
	policy.clearCodexExternalWatches()
	if watcher.watchedCount() != 0 || len(*emitted) != 0 {
		t.Fatalf("Clear 后应零残留零推送：watched=%d emitted=%d", watcher.watchedCount(), len(*emitted))
	}
}

func TestCodexExternalWatcherReadOnlyLockAndSQLiteFallback(t *testing.T) {
	codexHome := t.TempDir()
	lockDir := filepath.Join(codexHome, "thread-writer-locks")
	if err := os.MkdirAll(lockDir, 0o700); err != nil {
		t.Fatal(err)
	}
	lockFile := filepath.Join(lockDir, "thr-ro.lock")
	if err := os.WriteFile(lockFile, []byte("lock"), 0o600); err != nil {
		t.Fatal(err)
	}
	lockBefore, err := os.Stat(lockFile)
	if err != nil {
		t.Fatal(err)
	}

	rollout := filepath.Join(codexHome, "sessions", "rollout-thr-ro.jsonl")
	if err := os.MkdirAll(filepath.Dir(rollout), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(rollout, []byte("seed\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(codexHome, "state_5.sqlite")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`create table threads (id text primary key, rollout_path text); insert into threads values ('thr-ro', ?);`, rollout); err != nil {
		db.Close()
		t.Fatal(err)
	}
	db.Close()
	if err := os.Chmod(dbPath, 0o400); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dbPath, 0o600) })

	// 真实 WriterLockInspector 实例，只读验证不会触碰或删除锁文件；SQLite 回退查 rollout。
	inspector := appserver.NewWriterLockInspector(codexHome)
	stub := &mutableStubWriterLocks{codexHome: inspector.CodexHome(), held: map[string]struct{}{"thr-ro": {}}, known: true}
	policy, watcher, emitted, now := newTestCodexExternalWatcher(t, stub, "thr-ro")
	oldMod := now.Add(-1 * time.Minute)
	if err := os.Chtimes(rollout, oldMod, oldMod); err != nil {
		t.Fatal(err)
	}

	// thread/read 不带 path，触发 SQLite 只读回退定位 rollout。
	readResp := []byte(`{"id":8,"result":{"thread":{"id":"thr-ro","status":{"type":"notLoaded"}}}}`)
	rewritten := policy.observeCodexThreadReadWriterHolder(readResp, "thr-ro")
	var decoded struct {
		Result struct {
			Thread map[string]any `json:"thread"`
		} `json:"result"`
	}
	if err := json.Unmarshal(rewritten, &decoded); err != nil {
		t.Fatal(err)
	}
	if rev, _ := decoded.Result.Thread["transcriptRevision"].(string); !strings.HasPrefix(rev, "v1:") {
		t.Fatalf("应通过 mode=ro SQLite 查到 rollout 并产出 revision：%v", decoded.Result.Thread)
	}

	// 验证真实锁文件未被改动或删除。
	_, _ = inspector.HeldThreads([]string{"thr-ro"})
	lockAfter, err := os.Stat(lockFile)
	if err != nil {
		t.Fatalf("锁文件绝不能被删除：%v", err)
	}
	if !lockAfter.ModTime().Equal(lockBefore.ModTime()) || lockAfter.Size() != lockBefore.Size() {
		t.Fatalf("锁文件绝不能被修改：before=%+v after=%+v", lockBefore, lockAfter)
	}

	// rollout 增长后应推 transcript_growth。
	*now = now.Add(3 * time.Second)
	if err := os.WriteFile(rollout, []byte("seed\nappended\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(rollout, *now, *now); err != nil {
		t.Fatal(err)
	}
	watcher.pollOnce()
	if len(*emitted) != 1 {
		t.Fatalf("SQLite 定位的 rollout 增长应触发推送，got=%d", len(*emitted))
	}
	assertNoSensitiveFieldsInCodexFrame(t, (*emitted)[0], rollout)
}

func TestExternalSyncPassthroughAndPushLiveActivityPermissionIsolation(t *testing.T) {
	provider := newFakePushProvider(t)
	server, router := pushTestFixture(t, "ws://unused", provider.server.URL)
	supported := true
	registerPushDeviceWithCapability(t, server, "device-1", &supported)
	if status, _ := pushJSONRequest(t, server, http.MethodPost, "/api/push/live-activities",
		liveActivityRegistration("device-1", "start", "mpt1.1.start", "")); status != http.StatusOK {
		t.Fatalf("注册 Live Activity 失败：status=%d", status)
	}
	projectDir := router.cfg.Projects[0].Path
	scope, _ := router.gatewayScopeForPath(projectDir)

	router.allowGatewayThread(appServerGatewayAllowedThread{
		id:                        "claude-held",
		runtimeID:                 "claude",
		cwd:                       projectDir,
		scopeID:                   scope.id,
		canAcceptDirectInput:      false,
		directInputKnown:          true,
		explicitDirectInputDenied: true,
	})
	router.allowGatewayThread(appServerGatewayAllowedThread{
		id:        "codex-held",
		runtimeID: "codex",
		cwd:       projectDir,
		scopeID:   scope.id,
	})

	// 1) Claude transcript_growth：必须原样透传，且不发 waiting 推送、不驱动 Live Activity、不解锁权限、不空转 epoch。
	claudePolicy := newAppServerGatewayPolicy(router, "claude")
	defer claudePolicy.close()
	router.gatewayThreadsMu.Lock()
	epochBefore := router.gatewayThreadsMutationEpoch
	router.gatewayThreadsMu.Unlock()

	growthFrame := []byte(`{"method":"thread/status/changed","params":{"threadId":"claude-held","status":{"type":"active","activeFlags":["waitingOnApproval"]},"canAcceptDirectInput":false,"claudeOwner":{"pid":99,"status":"waiting","waitingKind":"permission","statusUpdatedAt":1700000000123},"externalActivity":"busy","transcriptRevision":"v1:2048:1700000000500","transcriptUpdatedAt":1700000000500,"externalSyncReason":"transcript_growth"}}`)
	forwarded, forward, policyErr := claudePolicy.observeUpstreamFrame(websocket.TextMessage, growthFrame)
	if policyErr != nil || !forward || string(forwarded) != string(growthFrame) {
		t.Fatalf("Claude transcript_growth 应原样透传：forward=%v err=%v", forward, policyErr)
	}

	// 异常带 canAcceptDirectInput:true 的 transcript_growth 也绝不能解锁写权限。
	badUnlockGrowth := []byte(`{"method":"thread/status/changed","params":{"threadId":"claude-held","status":{"type":"idle"},"canAcceptDirectInput":true,"claudeOwner":null,"externalSyncReason":"transcript_growth"}}`)
	claudePolicy.observeUpstreamFrame(websocket.TextMessage, badUnlockGrowth)
	if thread, ok := claudePolicy.allowedThread("claude-held"); !ok || thread.canAcceptDirectInput {
		t.Fatalf("transcript_growth 不得解锁直接输入权限：%+v", thread)
	}
	router.gatewayThreadsMu.Lock()
	epochAfter := router.gatewayThreadsMutationEpoch
	router.gatewayThreadsMu.Unlock()
	if epochAfter != epochBefore {
		t.Fatalf("稳态 transcript_growth 不应空转 mutation epoch：before=%d after=%d", epochBefore, epochAfter)
	}

	// 2) Codex 合成外部帧（不带 canAcceptDirectInput/claudeOwner）：不改写权限、不驱动推送或 Live Activity。
	codexPolicy := newAppServerGatewayPolicy(router, "codex")
	defer codexPolicy.close()
	codexBefore, _ := codexPolicy.allowedThread("codex-held")
	codexExternalFrame := buildCodexExternalStatusNotification(
		"codex-held", true, externalActivityBusy, externalSyncGrowth, "v1:1024:1700000000000", time.UnixMilli(1700000000000),
	)
	codexPolicy.observeUpstreamFrame(websocket.TextMessage, codexExternalFrame)
	// 防御性测试：即使 Codex 外部占用帧带有 active 状态与 writerHeldElsewhere / externalSyncReason，也不得驱动 Live Activity。
	codexSyntheticActive := []byte(`{"method":"thread/status/changed","params":{"threadId":"codex-held","status":{"type":"active","activeFlags":[]},"writerHeldElsewhere":true,"externalActivity":"busy","externalSyncReason":"ownership"}}`)
	codexPolicy.observeUpstreamFrame(websocket.TextMessage, codexSyntheticActive)
	codexAfter, _ := codexPolicy.allowedThread("codex-held")
	if codexBefore.canAcceptDirectInput != codexAfter.canAcceptDirectInput ||
		codexBefore.directInputKnown != codexAfter.directInputKnown ||
		codexBefore.explicitDirectInputDenied != codexAfter.explicitDirectInputDenied {
		t.Fatalf("Codex 合成外部帧不得改写 Codex 权限：before=%+v after=%+v", codexBefore, codexAfter)
	}

	// 稍等异步推送通道确认 0 条 APNs/LiveActivity 误发。
	time.Sleep(60 * time.Millisecond)
	if provider.count() != 0 {
		t.Fatalf("transcript_growth 与 Codex 合成帧不得触发任何推送/LiveActivity，got=%d", provider.count())
	}

	// 3) 正常 Claude ownership waiting 仍照常触发等待提醒（回归保护）。
	waitingOwnership := []byte(`{"method":"thread/status/changed","params":{"threadId":"claude-held","status":{"type":"active","activeFlags":["waitingOnApproval"]},"canAcceptDirectInput":false,"claudeOwner":{"pid":99,"status":"waiting","waitingKind":"permission","statusUpdatedAt":1700000000999},"externalActivity":"waiting","externalSyncReason":"ownership"}}`)
	claudePolicy.observeUpstreamFrame(websocket.TextMessage, waitingOwnership)
	provider.waitFor(t, pushbridge.EventHolderWaiting)
}

func TestHistoryBudgetAllowsThrottledIncrementalSyncAndPreservesLimit(t *testing.T) {
	router := &Router{}
	policy := newAppServerGatewayPolicy(router, "codex")
	defer policy.close()

	// 模拟 iOS 旁观态节流增量同步：15s 内 4 次 (thread/turns/list(limit:1, summary) + thread/items/list(turnId))。
	for i := 1; i <= 4; i++ {
		turnsID := json.RawMessage(`"turns-` + string(rune('0'+i)) + `"`)
		if err := policy.reserveHistoryRequest(&turnsID, "thread/turns/list", map[string]any{
			"threadId":      "thr-sync",
			"limit":         json.Number("1"),
			"sortDirection": "desc",
			"itemsView":     "summary",
		}, 128); err != nil {
			t.Fatalf("第 %d 次增量 turns 同步不应撞限流：%v", i, err)
		}
		policy.consumePendingHistoryRequest(&turnsID)

		itemsID := json.RawMessage(`"items-` + string(rune('0'+i)) + `"`)
		if err := policy.reserveHistoryRequest(&itemsID, "thread/items/list", map[string]any{
			"threadId": "thr-sync",
			"turnId":   "turn-latest",
			"limit":    json.Number("50"),
		}, 128); err != nil {
			t.Fatalf("第 %d 次增量 items 同步不应撞限流：%v", i, err)
		}
		policy.consumePendingHistoryRequest(&itemsID)
	}

	// 第 5、6 次仍允许，第 7 次必须触发 15s/6次 防滥用限流，绝不削弱保护。
	for i := 5; i <= 6; i++ {
		id := json.RawMessage(`"turns-` + string(rune('0'+i)) + `"`)
		if err := policy.reserveHistoryRequest(&id, "thread/turns/list", map[string]any{
			"threadId":  "thr-sync",
			"limit":     json.Number("1"),
			"itemsView": "summary",
		}, 128); err != nil {
			t.Fatalf("第 %d 次（<=6）应通过：%v", i, err)
		}
		policy.consumePendingHistoryRequest(&id)
	}
	id7 := json.RawMessage(`"turns-7"`)
	err7 := policy.reserveHistoryRequest(&id7, "thread/turns/list", map[string]any{
		"threadId":  "thr-sync",
		"limit":     json.Number("1"),
		"itemsView": "summary",
	}, 128)
	if err7 == nil || !err7.historyBudgetRejected {
		t.Fatalf("第 7 次必须继续命中 15s/6次 历史限流保护：err=%+v", err7)
	}
}

func TestCodexExternalWatcherHintActivationBoundsAndAuthorization(t *testing.T) {
	dir := t.TempDir()
	rollout := filepath.Join(dir, "rollout-hint.jsonl")
	if err := os.WriteFile(rollout, []byte("hello\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	locks := &mutableStubWriterLocks{
		held:  map[string]struct{}{"t1": {}, "t2": {}, "t3": {}, "t-unauth": {}},
		known: true,
	}
	policy, watcher, emitted, now := newTestCodexExternalWatcher(t, locks, "t1", "t2", "t3")
	watcher.maxWatched = 2
	recentMod := now.Add(-2 * time.Second)
	if err := os.Chtimes(rollout, recentMod, recentMod); err != nil {
		t.Fatal(err)
	}

	// thread/list 线索进入后，通过 thread/turns/list 激活（非阻塞），首个 poll 推送 ownership + busy。
	watcher.RememberThreadListHolders([]codexThreadListHolderHint{
		{threadID: "t1", notLoaded: true, held: true, known: true, rolloutPath: rollout},
		{threadID: "t2", notLoaded: true, held: true, known: true, rolloutPath: rollout},
		{threadID: "t3", notLoaded: true, held: true, known: true, rolloutPath: rollout},
		{threadID: "t-unauth", notLoaded: true, held: true, known: true, rolloutPath: rollout},
	})
	policy.observeCodexClientThreadWatch("thread/turns/list", map[string]any{"threadId": "t1"})
	watcher.pollOnce()
	if len(*emitted) != 1 {
		t.Fatalf("线索激活且 rollout 刚写入时应推送 1 条 ownership busy，got=%d", len(*emitted))
	}
	params := decodeCodexNotification(t, (*emitted)[0])
	if params["threadId"] != "t1" || params["externalActivity"] != externalActivityBusy || params["externalSyncReason"] != externalSyncOwnership {
		t.Fatalf("线索激活首条通知字段不符：%v", params)
	}

	// 验证 maxWatched=2 有界淘汰（t1 被淘汰，保留 t2、t3）。
	*now = now.Add(time.Second)
	policy.observeCodexClientThreadWatch("thread/turns/list", map[string]any{"threadId": "t2"})
	*now = now.Add(time.Second)
	policy.observeCodexClientThreadWatch("thread/turns/list", map[string]any{"threadId": "t3"})
	if watcher.watchedCount() != 2 {
		t.Fatalf("受控集合上限应为 2，got=%d", watcher.watchedCount())
	}

	// 未授权线程 t-unauth 即使误入监听集合，pollOnce 也必须静默移除、零推送。
	watcher.ActivateFromClientRead("t-unauth")
	beforeCount := len(*emitted)
	watcher.pollOnce()
	for _, raw := range (*emitted)[beforeCount:] {
		p := decodeCodexNotification(t, raw)
		if p["threadId"] == "t-unauth" {
			t.Fatalf("未授权线程绝不能收到合成通知：%v", p)
		}
	}
}

func jsonString(value string) string {
	encoded, _ := json.Marshal(value)
	return string(encoded)
}

func TestDesktopSettingsOnlyAnnotateMatchingExternalThreadReads(t *testing.T) {
	home := t.TempDir()
	cwd := t.TempDir()
	db, err := sql.Open("sqlite", filepath.Join(home, "state_5.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT, sandbox_policy TEXT, approval_mode TEXT, model TEXT);
        INSERT INTO threads VALUES('desktop',?,'{"type":"workspace-write","writable_roots":["omit-this"]}','on-request','test-model');`, cwd); err != nil {
		t.Fatal(err)
	}
	locks := &mutableStubWriterLocks{codexHome: home, held: map[string]struct{}{"desktop": {}}, known: true}
	policy := newAppServerGatewayPolicy(&Router{codexWriterLocks: locks}, "codex")
	for _, tc := range []struct {
		status, cwd, id string
		ok              bool
	}{
		{"notLoaded", cwd, "desktop", true},
		{"notLoaded", t.TempDir(), "desktop", false},
		{"notLoaded", cwd, "other", false},
		{"idle", cwd, "desktop", false},
	} {
		payload := []byte(`{"id":1,"result":{"thread":{"id":"desktop","cwd":` + jsonString(tc.cwd) + `,"status":{"type":"` + tc.status + `"},"mimiLastDesktopSettings":{"access":"spoof"}}}}`)
		got := string(policy.observeCodexThreadReadWriterHolder(payload, tc.id))
		if strings.Contains(got, "spoof") || strings.Contains(got, "omit-this") || strings.Contains(got, gatewayDesktopSettingsField) != tc.ok || strings.Contains(got, "workspaceWrite") != tc.ok {
			t.Errorf("unexpected settings for %v: %s", tc, got)
		}
	}
}
