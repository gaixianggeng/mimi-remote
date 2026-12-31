package httpapi

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/codexhistory"
)

const (
	gatewayExternalActivityField    = "externalActivity"
	gatewayTranscriptRevisionField  = "transcriptRevision"
	gatewayTranscriptUpdatedAtField = "transcriptUpdatedAt"
	gatewayExternalSyncReasonField  = "externalSyncReason"

	externalActivityBusy  = "busy"
	externalActivityIdle  = "idle"
	externalSyncOwnership = "ownership"
	externalSyncGrowth    = "transcript_growth"
	externalSyncReleased  = "released"

	defaultCodexExternalPollInterval          = 2 * time.Second
	defaultCodexExternalMinGrowthEmitInterval = 2 * time.Second
	defaultCodexExternalInitialBusyFreshness  = 10 * time.Second
	defaultCodexExternalBusyIdleTimeout       = 15 * time.Second
	defaultCodexExternalWatchIdleTTL          = 30 * time.Minute
	defaultCodexExternalRolloutRetryInterval  = 10 * time.Second
	defaultCodexExternalMaxWatchedThreads     = 4
	defaultCodexExternalMaxHeldHints          = 256
)

type gatewayWriterLockInspectorWithHome interface {
	CodexHome() string
}

type codexRolloutSnapshot struct {
	Activity    string
	Revision    string
	UpdatedAtMs int64
	UpdatedAtS  int64
	Size        int64
	ModTime     time.Time
	HasFile     bool
}

type codexExternalThreadHint struct {
	rolloutPath string
	updatedAt   time.Time
}

type codexWatchedExternalThread struct {
	threadID          string
	generation        uint64
	rolloutPath       string
	lastRolloutLookup time.Time
	hasFile           bool
	lastSize          int64
	lastModTime       time.Time
	lastRevision      string
	activity          string
	lastGrowthAt      time.Time
	lastEmitAt        time.Time
	lastTouchAt       time.Time
	pendingGrowth     bool
	needsInitialEmit  bool
}

type codexThreadListHolderHint struct {
	threadID    string
	notLoaded   bool
	held        bool
	known       bool
	rolloutPath string
}

// codexExternalActivityWatcher 为 Codex 非共享模式（Desktop "This Mac" 等外部进程占锁、
// 共享 App Server 报告 notLoaded）提供严格只读的外部活跃度与 rollout 增长监测。
//
// 硬边界：
//   - 绝不打开、加锁或删除 thread-writer-locks/*.lock，只复用 WriterLockInspector 的只读结果；
//   - 绝不向客户端暴露本机 rollout 路径、PID 或文件内容，只发不透明 revision（v1:<size>:<mtimeMs>）；
//   - 合成通知一律固定 status={"type":"notLoaded"} 且不带 canAcceptDirectInput/claudeOwner；
//   - 仅在存在被观测会话时按需启动单条轮询协程，集合为空、客户端断开或连接关闭时自动退出。
type codexExternalActivityWatcher struct {
	ctx           context.Context
	policy        *appServerGatewayPolicy
	locks         gatewayWriterLockInspector
	send          func(payload []byte)
	nowFunc       func() time.Time
	statFile      func(path string) (os.FileInfo, error)
	lookupRollout func(threadID string) (string, bool)

	pollInterval          time.Duration
	minGrowthEmitInterval time.Duration
	initialBusyFreshness  time.Duration
	busyIdleTimeout       time.Duration
	watchIdleTTL          time.Duration
	rolloutRetryInterval  time.Duration
	maxWatched            int
	maxHints              int

	mu          sync.Mutex
	closed      bool
	stopCh      chan struct{}
	wakeCh      chan struct{}
	loopRunning bool
	nextGen     uint64
	watched     map[string]*codexWatchedExternalThread
	heldHints   map[string]codexExternalThreadHint
}

func newCodexExternalActivityWatcher(
	ctx context.Context,
	policy *appServerGatewayPolicy,
	locks gatewayWriterLockInspector,
	send func(payload []byte),
) *codexExternalActivityWatcher {
	if ctx == nil {
		ctx = context.Background()
	}
	var codexHome string
	if withHome, ok := locks.(gatewayWriterLockInspectorWithHome); ok {
		codexHome = strings.TrimSpace(withHome.CodexHome())
	}
	w := &codexExternalActivityWatcher{
		ctx:                   ctx,
		policy:                policy,
		locks:                 locks,
		send:                  send,
		nowFunc:               time.Now,
		statFile:              os.Stat,
		pollInterval:          defaultCodexExternalPollInterval,
		minGrowthEmitInterval: defaultCodexExternalMinGrowthEmitInterval,
		initialBusyFreshness:  defaultCodexExternalInitialBusyFreshness,
		busyIdleTimeout:       defaultCodexExternalBusyIdleTimeout,
		watchIdleTTL:          defaultCodexExternalWatchIdleTTL,
		rolloutRetryInterval:  defaultCodexExternalRolloutRetryInterval,
		maxWatched:            defaultCodexExternalMaxWatchedThreads,
		maxHints:              defaultCodexExternalMaxHeldHints,
		stopCh:                make(chan struct{}),
		wakeCh:                make(chan struct{}, 1),
		watched:               map[string]*codexWatchedExternalThread{},
		heldHints:             map[string]codexExternalThreadHint{},
	}
	if codexHome != "" {
		w.lookupRollout = func(threadID string) (string, bool) {
			return codexhistory.LookupRolloutPath(codexHome, threadID)
		}
	}
	return w
}

func (w *codexExternalActivityWatcher) now() time.Time {
	if w != nil && w.nowFunc != nil {
		return w.nowFunc()
	}
	return time.Now()
}

func (w *codexExternalActivityWatcher) stat(path string) (os.FileInfo, bool) {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" || !filepath.IsAbs(trimmed) {
		return nil, false
	}
	statFn := os.Stat
	if w != nil && w.statFile != nil {
		statFn = w.statFile
	}
	info, err := statFn(trimmed)
	if err != nil || info.IsDir() || !info.Mode().IsRegular() {
		return nil, false
	}
	return info, true
}

func (w *codexExternalActivityWatcher) resolveRolloutPath(threadID string, hint string) string {
	if _, ok := w.stat(hint); ok {
		return strings.TrimSpace(hint)
	}
	if w != nil && w.lookupRollout != nil {
		if path, ok := w.lookupRollout(threadID); ok {
			if _, valid := w.stat(path); valid {
				return strings.TrimSpace(path)
			}
		}
	}
	return ""
}

func formatTranscriptRevision(size int64, modTime time.Time) string {
	if size < 0 || modTime.IsZero() {
		return ""
	}
	return fmt.Sprintf("v1:%d:%d", size, modTime.UnixMilli())
}

func snapshotFromRolloutInfo(info os.FileInfo, now time.Time, initialBusyFreshness time.Duration) codexRolloutSnapshot {
	if info == nil || info.IsDir() || !info.Mode().IsRegular() {
		return codexRolloutSnapshot{Activity: externalActivityIdle}
	}
	size := info.Size()
	mtime := info.ModTime()
	activity := externalActivityIdle
	if age := now.Sub(mtime); age <= initialBusyFreshness {
		activity = externalActivityBusy
	}
	return codexRolloutSnapshot{
		Activity:    activity,
		Revision:    formatTranscriptRevision(size, mtime),
		UpdatedAtMs: mtime.UnixMilli(),
		UpdatedAtS:  mtime.Unix(),
		Size:        size,
		ModTime:     mtime,
		HasFile:     true,
	}
}

func probeCodexRolloutSnapshot(
	locks gatewayWriterLockInspector,
	threadID string,
	rolloutPathHint string,
	now time.Time,
) codexRolloutSnapshot {
	statRegular := func(path string) (os.FileInfo, bool) {
		trimmed := strings.TrimSpace(path)
		if trimmed == "" || !filepath.IsAbs(trimmed) {
			return nil, false
		}
		info, err := os.Stat(trimmed)
		if err != nil || info.IsDir() || !info.Mode().IsRegular() {
			return nil, false
		}
		return info, true
	}
	if info, ok := statRegular(rolloutPathHint); ok {
		return snapshotFromRolloutInfo(info, now, defaultCodexExternalInitialBusyFreshness)
	}
	if withHome, ok := locks.(gatewayWriterLockInspectorWithHome); ok {
		if home := strings.TrimSpace(withHome.CodexHome()); home != "" {
			if path, found := codexhistory.LookupRolloutPath(home, threadID); found {
				if info, valid := statRegular(path); valid {
					return snapshotFromRolloutInfo(info, now, defaultCodexExternalInitialBusyFreshness)
				}
			}
		}
	}
	return codexRolloutSnapshot{Activity: externalActivityIdle}
}

// WatchFromThreadRead 在 thread/read 确认某 Codex 会话处于 notLoaded + writerHeldElsewhere 时
// 计算初始只读快照并登记监听，返回供 thread/read 响应附带的初始字段。
func (w *codexExternalActivityWatcher) WatchFromThreadRead(threadID string, rolloutPathHint string) codexRolloutSnapshot {
	threadID = strings.TrimSpace(threadID)
	if w == nil || threadID == "" {
		return codexRolloutSnapshot{Activity: externalActivityIdle}
	}
	now := w.now()

	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return codexRolloutSnapshot{Activity: externalActivityIdle}
	}
	if strings.TrimSpace(rolloutPathHint) == "" {
		if existing, ok := w.watched[threadID]; ok && existing.rolloutPath != "" {
			rolloutPathHint = existing.rolloutPath
		} else if hint, ok := w.heldHints[threadID]; ok && hint.rolloutPath != "" {
			rolloutPathHint = hint.rolloutPath
		}
	}
	w.mu.Unlock()

	rolloutPath := w.resolveRolloutPath(threadID, rolloutPathHint)
	var snapshot codexRolloutSnapshot
	if info, ok := w.stat(rolloutPath); ok {
		snapshot = snapshotFromRolloutInfo(info, now, w.initialBusyFreshness)
	} else {
		snapshot = codexRolloutSnapshot{Activity: externalActivityIdle}
	}

	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return snapshot
	}
	entry, exists := w.watched[threadID]
	if !exists {
		w.evictWatchedIfFullLocked()
		w.nextGen++
		entry = &codexWatchedExternalThread{
			threadID:   threadID,
			generation: w.nextGen,
		}
		w.watched[threadID] = entry
	}
	if rolloutPath != "" {
		entry.rolloutPath = rolloutPath
	}
	entry.lastRolloutLookup = now
	entry.lastTouchAt = now
	entry.needsInitialEmit = false
	entry.pendingGrowth = false
	if snapshot.HasFile {
		entry.hasFile = true
		entry.lastSize = snapshot.Size
		entry.lastModTime = snapshot.ModTime
		entry.lastRevision = snapshot.Revision
	}
	entry.activity = snapshot.Activity
	if snapshot.Activity == externalActivityBusy && !snapshot.ModTime.IsZero() {
		entry.lastGrowthAt = snapshot.ModTime
	} else {
		entry.lastGrowthAt = time.Time{}
	}
	w.rememberHeldHintLocked(threadID, rolloutPath, now)
	w.ensureLoopLocked()
	return snapshot
}

// RememberThreadListHolders 纯内存更新 thread/list 观测到的 Codex 外部持有线索；
// 已在共享 App Server 加载的会话立即停止外部监听。
func (w *codexExternalActivityWatcher) RememberThreadListHolders(items []codexThreadListHolderHint) {
	if w == nil || len(items) == 0 {
		return
	}
	now := w.now()
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return
	}
	for _, item := range items {
		threadID := strings.TrimSpace(item.threadID)
		if threadID == "" {
			continue
		}
		if !item.notLoaded {
			delete(w.watched, threadID)
			delete(w.heldHints, threadID)
			continue
		}
		if item.held {
			w.rememberHeldHintLocked(threadID, item.rolloutPath, now)
			if existing, ok := w.watched[threadID]; ok && existing.rolloutPath == "" && strings.TrimSpace(item.rolloutPath) != "" {
				existing.rolloutPath = strings.TrimSpace(item.rolloutPath)
			}
			continue
		}
		if item.known {
			delete(w.heldHints, threadID)
		}
	}
}

// ActivateFromClientRead 在客户端读取某条历史（thread/turns/list 或 thread/items/list）时
// 以纯内存方式激活已被 thread/list 标注为外部持有的会话监听，绝不在请求通道上同步阻塞 I/O。
func (w *codexExternalActivityWatcher) ActivateFromClientRead(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if w == nil || threadID == "" {
		return
	}
	now := w.now()
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return
	}
	if entry, ok := w.watched[threadID]; ok {
		entry.lastTouchAt = now
		return
	}
	hint, ok := w.heldHints[threadID]
	if !ok {
		return
	}
	w.evictWatchedIfFullLocked()
	w.nextGen++
	w.watched[threadID] = &codexWatchedExternalThread{
		threadID:         threadID,
		generation:       w.nextGen,
		rolloutPath:      hint.rolloutPath,
		activity:         externalActivityIdle,
		lastTouchAt:      now,
		needsInitialEmit: true,
	}
	w.ensureLoopLocked()
	select {
	case w.wakeCh <- struct{}{}:
	default:
	}
}

func (w *codexExternalActivityWatcher) Unwatch(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if w == nil || threadID == "" {
		return
	}
	w.mu.Lock()
	delete(w.watched, threadID)
	w.mu.Unlock()
}

func (w *codexExternalActivityWatcher) MarkLoaded(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if w == nil || threadID == "" {
		return
	}
	w.mu.Lock()
	delete(w.watched, threadID)
	delete(w.heldHints, threadID)
	w.mu.Unlock()
}

// Clear 在 broker 失去前台连接（detach）时清空活跃监听集合，避免后台空转轮询。
func (w *codexExternalActivityWatcher) Clear() {
	if w == nil {
		return
	}
	w.mu.Lock()
	clear(w.watched)
	w.mu.Unlock()
}

func (w *codexExternalActivityWatcher) Close() {
	if w == nil {
		return
	}
	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return
	}
	w.closed = true
	close(w.stopCh)
	w.watched = nil
	w.heldHints = nil
	w.mu.Unlock()
}

func (w *codexExternalActivityWatcher) watchedCount() int {
	if w == nil {
		return 0
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	return len(w.watched)
}

func (w *codexExternalActivityWatcher) rememberHeldHintLocked(threadID string, rolloutPath string, now time.Time) {
	if w.heldHints == nil {
		w.heldHints = map[string]codexExternalThreadHint{}
	}
	rolloutPath = strings.TrimSpace(rolloutPath)
	if existing, ok := w.heldHints[threadID]; ok {
		if rolloutPath == "" {
			rolloutPath = existing.rolloutPath
		}
		w.heldHints[threadID] = codexExternalThreadHint{rolloutPath: rolloutPath, updatedAt: now}
		return
	}
	if w.maxHints > 0 && len(w.heldHints) >= w.maxHints {
		oldestID := ""
		var oldestAt time.Time
		for id, hint := range w.heldHints {
			if oldestID == "" || hint.updatedAt.Before(oldestAt) {
				oldestID = id
				oldestAt = hint.updatedAt
			}
		}
		if oldestID != "" {
			delete(w.heldHints, oldestID)
		}
	}
	w.heldHints[threadID] = codexExternalThreadHint{rolloutPath: rolloutPath, updatedAt: now}
}

func (w *codexExternalActivityWatcher) evictWatchedIfFullLocked() {
	if w.maxWatched <= 0 || len(w.watched) < w.maxWatched {
		return
	}
	oldestID := ""
	var oldestTouch time.Time
	for id, entry := range w.watched {
		if oldestID == "" || entry.lastTouchAt.Before(oldestTouch) {
			oldestID = id
			oldestTouch = entry.lastTouchAt
		}
	}
	if oldestID != "" {
		delete(w.watched, oldestID)
	}
}

func (w *codexExternalActivityWatcher) ensureLoopLocked() {
	if w.closed || w.loopRunning || w.pollInterval <= 0 || w.send == nil || w.locks == nil {
		return
	}
	w.loopRunning = true
	go w.runLoop()
}

func (w *codexExternalActivityWatcher) runLoop() {
	ticker := time.NewTicker(w.pollInterval)
	defer func() {
		ticker.Stop()
		w.mu.Lock()
		w.loopRunning = false
		restart := !w.closed && len(w.watched) > 0 && w.ctx.Err() == nil
		if restart {
			w.loopRunning = true
		}
		w.mu.Unlock()
		if restart {
			go w.runLoop()
		}
	}()
	for {
		select {
		case <-w.stopCh:
			return
		case <-w.ctx.Done():
			return
		case <-w.wakeCh:
			if !w.pollOnce() {
				return
			}
		case <-ticker.C:
			if !w.pollOnce() {
				return
			}
		}
	}
}

type codexExternalPollOutcome struct {
	entry     codexWatchedExternalThread
	remove    bool
	dropHint  bool
	emitFrame []byte
}

func (w *codexExternalActivityWatcher) pollOnce() bool {
	if w == nil || w.locks == nil {
		return false
	}
	w.mu.Lock()
	if w.closed || len(w.watched) == 0 {
		w.mu.Unlock()
		return false
	}
	snapshots := make([]codexWatchedExternalThread, 0, len(w.watched))
	ids := make([]string, 0, len(w.watched))
	for _, entry := range w.watched {
		snapshots = append(snapshots, *entry)
		ids = append(ids, entry.threadID)
	}
	w.mu.Unlock()

	now := w.now()
	held, known := w.locks.HeldThreads(ids)
	outcomes := make([]codexExternalPollOutcome, 0, len(snapshots))
	for _, entry := range snapshots {
		outcomes = append(outcomes, w.evaluateEntry(entry, held, known, now))
	}

	var toSend [][]byte
	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return false
	}
	for _, outcome := range outcomes {
		current, ok := w.watched[outcome.entry.threadID]
		if !ok || current.generation != outcome.entry.generation {
			// 并发退订、切回共享加载或 detach 后，丢弃已过时的探测结果与待发通知。
			continue
		}
		if outcome.dropHint {
			delete(w.heldHints, outcome.entry.threadID)
		}
		if outcome.remove {
			delete(w.watched, outcome.entry.threadID)
		} else {
			updated := outcome.entry
			if current.lastTouchAt.After(updated.lastTouchAt) {
				updated.lastTouchAt = current.lastTouchAt
			}
			*current = updated
		}
		if len(outcome.emitFrame) > 0 {
			toSend = append(toSend, outcome.emitFrame)
		}
	}
	keepRunning := len(w.watched) > 0
	w.mu.Unlock()

	if w.send != nil {
		for _, frame := range toSend {
			w.send(frame)
		}
	}
	return keepRunning
}

func (w *codexExternalActivityWatcher) evaluateEntry(
	entry codexWatchedExternalThread,
	held map[string]struct{},
	known bool,
	now time.Time,
) codexExternalPollOutcome {
	if w.policy != nil {
		if _, allowed := w.policy.allowedThread(entry.threadID); !allowed {
			return codexExternalPollOutcome{entry: entry, remove: true, dropHint: true}
		}
	}
	_, isHeld := held[entry.threadID]
	if !isHeld {
		if known {
			// 锁已明确释放：做最后一次只读 stat 以携带最新 revision/mtime，然后通知解锁并停止监听。
			if info, ok := w.stat(entry.rolloutPath); ok {
				entry.hasFile = true
				entry.lastSize = info.Size()
				entry.lastModTime = info.ModTime()
				entry.lastRevision = formatTranscriptRevision(entry.lastSize, entry.lastModTime)
			}
			frame := buildCodexExternalStatusNotification(
				entry.threadID,
				false,
				externalActivityIdle,
				externalSyncReleased,
				entry.lastRevision,
				entry.lastModTime,
			)
			return codexExternalPollOutcome{entry: entry, remove: true, dropHint: true, emitFrame: frame}
		}
		if w.watchExpired(entry, now) {
			return codexExternalPollOutcome{entry: entry, remove: true}
		}
		return codexExternalPollOutcome{entry: entry}
	}

	if entry.rolloutPath == "" && (entry.lastRolloutLookup.IsZero() || now.Sub(entry.lastRolloutLookup) >= w.rolloutRetryInterval) {
		entry.lastRolloutLookup = now
		if path := w.resolveRolloutPath(entry.threadID, ""); path != "" {
			entry.rolloutPath = path
		}
	}

	var emitFrame []byte
	if info, ok := w.stat(entry.rolloutPath); ok {
		size := info.Size()
		mtime := info.ModTime()
		rev := formatTranscriptRevision(size, mtime)
		if entry.needsInitialEmit {
			entry.needsInitialEmit = false
			entry.hasFile = true
			entry.lastSize = size
			entry.lastModTime = mtime
			entry.lastRevision = rev
			snap := snapshotFromRolloutInfo(info, now, w.initialBusyFreshness)
			entry.activity = snap.Activity
			if snap.Activity == externalActivityBusy {
				entry.lastGrowthAt = mtime
				entry.lastEmitAt = now
				emitFrame = buildCodexExternalStatusNotification(
					entry.threadID, true, externalActivityBusy, externalSyncOwnership, rev, mtime,
				)
			}
		} else {
			grew := (entry.hasFile && size > entry.lastSize) ||
				(!entry.hasFile && size > 0 && now.Sub(mtime) <= w.initialBusyFreshness)
			switch {
			case grew:
				prevActivity := entry.activity
				entry.hasFile = true
				entry.lastSize = size
				entry.lastModTime = mtime
				entry.lastRevision = rev
				entry.lastGrowthAt = now
				entry.activity = externalActivityBusy
				if prevActivity != externalActivityBusy || entry.lastEmitAt.IsZero() || now.Sub(entry.lastEmitAt) >= w.minGrowthEmitInterval {
					entry.pendingGrowth = false
					entry.lastEmitAt = now
					emitFrame = buildCodexExternalStatusNotification(
						entry.threadID, true, externalActivityBusy, externalSyncGrowth, rev, mtime,
					)
				} else {
					entry.pendingGrowth = true
				}
			case !entry.hasFile || size < entry.lastSize:
				// 首次定位到静态旧文件或文件被截断，只校准基线，不误报增长或 busy。
				entry.hasFile = true
				entry.lastSize = size
				entry.lastModTime = mtime
				entry.lastRevision = rev
			case entry.pendingGrowth && (entry.lastEmitAt.IsZero() || now.Sub(entry.lastEmitAt) >= w.minGrowthEmitInterval):
				entry.pendingGrowth = false
				entry.lastEmitAt = now
				emitFrame = buildCodexExternalStatusNotification(
					entry.threadID, true, externalActivityBusy, externalSyncGrowth, entry.lastRevision, entry.lastModTime,
				)
			case entry.activity == externalActivityBusy && !entry.lastGrowthAt.IsZero() && now.Sub(entry.lastGrowthAt) >= w.busyIdleTimeout:
				entry.activity = externalActivityIdle
				entry.pendingGrowth = false
				entry.lastEmitAt = now
				emitFrame = buildCodexExternalStatusNotification(
					entry.threadID, true, externalActivityIdle, externalSyncOwnership, entry.lastRevision, entry.lastModTime,
				)
			}
		}
	} else {
		entry.needsInitialEmit = false
		if entry.activity == externalActivityBusy && !entry.lastGrowthAt.IsZero() && now.Sub(entry.lastGrowthAt) >= w.busyIdleTimeout {
			entry.activity = externalActivityIdle
			entry.pendingGrowth = false
			entry.lastEmitAt = now
			emitFrame = buildCodexExternalStatusNotification(
				entry.threadID, true, externalActivityIdle, externalSyncOwnership, entry.lastRevision, entry.lastModTime,
			)
		}
	}

	if emitFrame == nil && w.watchExpired(entry, now) {
		return codexExternalPollOutcome{entry: entry, remove: true}
	}
	return codexExternalPollOutcome{entry: entry, emitFrame: emitFrame}
}

func (w *codexExternalActivityWatcher) watchExpired(entry codexWatchedExternalThread, now time.Time) bool {
	if w.watchIdleTTL <= 0 {
		return false
	}
	lastActivity := entry.lastTouchAt
	if entry.lastGrowthAt.After(lastActivity) {
		lastActivity = entry.lastGrowthAt
	}
	return !lastActivity.IsZero() && now.Sub(lastActivity) > w.watchIdleTTL
}

// buildCodexExternalStatusNotification 构造 Codex 非共享外部占用合成通知。
// 按跨端协议约定：status 固定为 {"type":"notLoaded"}（绝不发 active），不携带
// canAcceptDirectInput / claudeOwner，也不包含任何本机路径、PID 或消息正文。
func buildCodexExternalStatusNotification(
	threadID string,
	writerHeldElsewhere bool,
	externalActivity string,
	syncReason string,
	transcriptRevision string,
	modTime time.Time,
) []byte {
	params := map[string]any{
		"threadId":                      threadID,
		"status":                        map[string]string{"type": "notLoaded"},
		gatewayWriterHeldElsewhereField: writerHeldElsewhere,
		gatewayExternalActivityField:    externalActivity,
		gatewayExternalSyncReasonField:  syncReason,
	}
	if transcriptRevision != "" {
		params[gatewayTranscriptRevisionField] = transcriptRevision
	}
	if !modTime.IsZero() {
		params[gatewayTranscriptUpdatedAtField] = modTime.UnixMilli()
		params["updatedAt"] = modTime.Unix()
	}
	payload, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "thread/status/changed",
		"params":  params,
	})
	if err != nil {
		return nil
	}
	return payload
}

func (p *appServerGatewayPolicy) attachCodexExternalWatcher(
	ctx context.Context,
	locks gatewayWriterLockInspector,
	send func(payload []byte),
) {
	if p == nil || p.runtimeID != appServerRuntimeCodexID || locks == nil || send == nil {
		return
	}
	watcher := newCodexExternalActivityWatcher(ctx, p, locks, send)
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		watcher.Close()
		return
	}
	previous := p.codexExternalWatcher
	p.codexExternalWatcher = watcher
	p.mu.Unlock()
	if previous != nil {
		previous.Close()
	}
}

func (p *appServerGatewayPolicy) codexWatcher() *codexExternalActivityWatcher {
	if p == nil {
		return nil
	}
	p.mu.Lock()
	watcher := p.codexExternalWatcher
	p.mu.Unlock()
	return watcher
}

func (p *appServerGatewayPolicy) clearCodexExternalWatches() {
	if w := p.codexWatcher(); w != nil {
		w.Clear()
	}
}

func (p *appServerGatewayPolicy) closeCodexExternalWatcher() {
	if p == nil {
		return
	}
	p.mu.Lock()
	watcher := p.codexExternalWatcher
	p.codexExternalWatcher = nil
	p.mu.Unlock()
	if watcher != nil {
		watcher.Close()
	}
}

func (p *appServerGatewayPolicy) observeCodexClientThreadWatch(method string, params map[string]any) {
	if p == nil || p.runtimeID != appServerRuntimeCodexID {
		return
	}
	w := p.codexWatcher()
	if w == nil {
		return
	}
	threadID, _ := gatewayStringParam(params, "threadId")
	if threadID == "" {
		return
	}
	switch method {
	case "thread/unsubscribe":
		w.Unwatch(threadID)
	case "thread/turns/list", "thread/items/list":
		w.ActivateFromClientRead(threadID)
	}
}

func (p *appServerGatewayPolicy) observeCodexExternalWatchNotification(frame *appServerGatewayFrame) {
	if p == nil || frame == nil || p.runtimeID != appServerRuntimeCodexID {
		return
	}
	method := strings.TrimSpace(frame.Method)
	switch method {
	case "turn/started", "turn/completed", "item/started", "item/completed", "thread/started", "thread/closed", "thread/status/changed":
	default:
		return
	}
	w := p.codexWatcher()
	if w == nil {
		return
	}
	threadID := appServerGatewayThreadIDFromParams(frame.Params)
	if threadID == "" {
		return
	}
	switch method {
	case "thread/closed":
		w.Unwatch(threadID)
	case "thread/status/changed":
		var params struct {
			Status json.RawMessage `json:"status"`
		}
		if json.Unmarshal(frame.Params, &params) == nil && len(params.Status) > 0 && !gatewayThreadStatusIsNotLoaded(params.Status) {
			w.MarkLoaded(threadID)
		}
	default:
		// 共享 App Server 自身发出的运行通知，说明该会话已在共享实例加载，必须停止外部监听。
		w.MarkLoaded(threadID)
	}
}

func (p *appServerGatewayPolicy) observeCodexLoadedThreadResponse(method string, result json.RawMessage, fallbackThreadID string) {
	if p == nil || p.runtimeID != appServerRuntimeCodexID {
		return
	}
	if method != "thread/resume" && method != "thread/start" && method != "thread/fork" {
		return
	}
	w := p.codexWatcher()
	if w == nil {
		return
	}
	threadID := strings.TrimSpace(fallbackThreadID)
	if len(result) > 0 {
		var body struct {
			Thread struct {
				ID string `json:"id"`
			} `json:"thread"`
		}
		if json.Unmarshal(result, &body) == nil && strings.TrimSpace(body.Thread.ID) != "" {
			threadID = strings.TrimSpace(body.Thread.ID)
		}
	}
	if threadID != "" {
		w.MarkLoaded(threadID)
	}
}

func (p *appServerGatewayPolicy) observeCodexThreadListWriterHolders(
	committed []committedThreadListRow,
	snapshot gatewayWriterHoldersSnapshot,
) {
	if p == nil || p.runtimeID != appServerRuntimeCodexID || !snapshot.enabled {
		return
	}
	w := p.codexWatcher()
	if w == nil || len(committed) == 0 {
		return
	}
	hints := make([]codexThreadListHolderHint, 0, len(committed))
	for _, row := range committed {
		notLoaded := gatewayThreadStatusIsNotLoaded(row.candidate.statusRaw)
		_, isHeld := snapshot.held[row.candidate.threadID]
		var rolloutPath string
		if rawPath, ok := row.candidate.itemFields["path"]; ok {
			_ = json.Unmarshal(rawPath, &rolloutPath)
		}
		hints = append(hints, codexThreadListHolderHint{
			threadID:    row.candidate.threadID,
			notLoaded:   notLoaded,
			held:        isHeld,
			known:       snapshot.known,
			rolloutPath: rolloutPath,
		})
	}
	w.RememberThreadListHolders(hints)
}
