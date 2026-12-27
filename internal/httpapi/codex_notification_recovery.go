package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
)

type codexPendingSnapshot struct {
	Profile string      `json:"profile"`
	Tasks   []codexTask `json:"tasks"`
}

func (o *codexNotificationObserver) load() {
	raw, err := config.ReadPrivatePreflightFile(o.path, 1<<20)
	if errors.Is(err, os.ErrNotExist) {
		return
	}
	var saved codexPendingSnapshot
	if err != nil || json.Unmarshal(raw, &saved) != nil || saved.Profile != o.router.push.ProfileID() || len(saved.Tasks) > codexPendingLimit {
		o.reason = "snapshot_invalid"
		return
	}
	now := time.Now()
	for _, t := range saved.Tasks {
		if t.Thread == "" || (t.Turn == "") == (t.Client == "") || t.Scope == "" || t.Since.After(now) || now.Sub(t.Since) >= codexGatewayBrokerDetachTTL ||
			o.router.push.HasRecordedTurn(appServerRuntimeCodexID, t.Thread, t.Turn) {
			o.changedLocked()
			continue
		}
		o.pending[t.codexTaskKey] = t
	}
}

// 只有单个写入者，磁盘延迟和上游核对都不占用网关帧的锁。
func (o *codexNotificationObserver) flush() {
	saved := codexPendingSnapshot{Profile: o.router.push.ProfileID()}
	if len(o.router.push.Devices().Active()) > 0 {
		o.mu.Lock()
		for _, t := range o.pending {
			saved.Tasks = append(saved.Tasks, t)
		}
		o.mu.Unlock()
	}
	if len(saved.Tasks) == 0 {
		if _, err := os.Lstat(o.path); errors.Is(err, os.ErrNotExist) {
			return
		}
	}
	raw, err := json.Marshal(saved)
	if err != nil || config.WritePrivateFile(o.path, raw) != nil {
		o.note("snapshot_write_failed")
	}
}

func (o *codexNotificationObserver) run(ctx context.Context, restore bool) {
	defer close(o.done)
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		timer := time.NewTicker(codexGatewayBrokerSweepInterval)
		defer timer.Stop()
		if restore {
			o.reconcile(ctx)
		}
		for {
			select {
			case <-ctx.Done():
				return
			case <-timer.C:
				o.reconcile(ctx)
			}
		}
	}()
	for {
		select {
		case <-o.dirty:
			o.flush()
		case <-ctx.Done():
			<-finished
			select {
			case <-o.dirty:
				o.flush()
			default:
			}
			return
		}
	}
}

// 共享 Router 的观察状态只保留当前 Mac 上真实观察到的任务。
// 未见过的桌面会话不从 thread/list 扫描，已关闭通知的 Mac 不启动后台 RPC。
func (o *codexNotificationObserver) reconcile(ctx context.Context) {
	now := time.Now()
	o.mu.Lock()
	for key, at := range o.consumed {
		if now.Sub(at) > codexGatewayBrokerDetachTTL {
			delete(o.consumed, key)
		}
	}
	empty := len(o.pending) == 0
	o.mu.Unlock()
	if empty {
		return
	}
	live := o.router.observedBrokerTurns()
	recipients := len(o.router.push.Devices().Active()) > 0
	o.mu.Lock()
	check := map[string]time.Time{}
	for k, t := range o.pending {
		if !recipients || now.Sub(t.Since) >= codexGatewayBrokerDetachTTL {
			delete(o.pending, k)
			o.changedLocked()
			continue
		}
		if t.check || !live[k] {
			if last, ok := check[t.Thread]; !ok || t.lastChecked.Before(last) {
				check[t.Thread] = t.lastChecked
			}
		}
	}
	// 同一线程的排队和活跃项必须一起对账。按上次检查顺序轮转，
	// 每次巡检只开少量短连接，全程串行，避免争抢工作台连接。
	threads := make([]string, 0, len(check))
	for thread := range check {
		threads = append(threads, thread)
	}
	sort.Slice(threads, func(i, j int) bool { return check[threads[i]].Before(check[threads[j]]) })
	if len(threads) > codexGatewayBrokerMax {
		threads = threads[:codexGatewayBrokerMax]
	}
	batch := map[string][]codexTask{}
	for _, thread := range threads {
		for k, t := range o.pending {
			if t.Thread == thread {
				t.lastChecked = now
				o.pending[k] = t
				batch[thread] = append(batch[thread], t)
			}
		}
	}
	o.mu.Unlock()
	for _, thread := range threads {
		if ctx.Err() != nil || len(o.router.push.Devices().Active()) == 0 {
			return
		}
		o.checkThread(ctx, thread, batch[thread])
	}
}

func (r *Router) observedBrokerTurns() map[codexTaskKey]bool {
	live := map[codexTaskKey]bool{}
	r.codexBrokerMu.Lock()
	defer r.codexBrokerMu.Unlock()
	for _, b := range r.codexBrokers {
		b.mu.Lock()
		if !b.closed {
			for key := range b.activeTurns {
				live[codexTaskKey{Thread: key.threadID, Turn: key.turnID}] = true
			}
			for key := range b.queuedTurns {
				live[codexTaskKey{Thread: key.threadID, Client: key.clientID}] = true
			}
		}
		b.mu.Unlock()
	}
	return live
}

func (o *codexNotificationObserver) checkThread(parent context.Context, thread string, tasks []codexTask) {
	const timeout = 6 * time.Second
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	r := o.router
	upstream, err := r.appServerUpstreamWebSocketURL()
	if err != nil {
		o.note("upstream_unavailable")
		return
	}
	headers, err := r.appServerUpstreamHeaders()
	if err != nil {
		o.note("upstream_unavailable")
		return
	}
	dialer, err := r.appServerUpstreamDialer(timeout)
	if err != nil {
		o.note("upstream_unavailable")
		return
	}
	conn, res, err := dialer.DialContext(ctx, upstream, headers)
	if res != nil && res.Body != nil {
		_ = res.Body.Close()
	}
	if err != nil {
		o.note("upstream_unavailable")
		return
	}
	defer conn.Close()
	conn.SetReadLimit(appServerGatewayReadLimit)
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	rpc := runtimeWebSocketRPC{conn: conn, dropNotifications: true, ignoreServerRequests: true}
	if _, err := rpc.initializeClient(ctx, "mimi_remote_notification_read", "Mimi Remote", r.version); err != nil {
		o.note("upstream_unavailable")
		return
	}
	var read struct {
		Thread struct {
			ID     string `json:"id"`
			CWD    string `json:"cwd"`
			Parent string `json:"parentThreadId"`
		} `json:"thread"`
	}
	if rpc.call(ctx, "thread/read", map[string]any{"threadId": thread, "includeTurns": false}, &read) != nil || read.Thread.ID != thread || !filepath.IsAbs(read.Thread.CWD) {
		o.note("thread_unverified")
		return
	}
	scope, ok := r.gatewayScopeForPath(read.Thread.CWD)
	current, found := r.gatewayThread(appServerRuntimeCodexID, thread)
	if !ok || scope.id == "" || read.Thread.Parent != "" || (found && (current.readOnlySubagent || current.scopeID != scope.id)) {
		o.retire(tasks)
		return
	}
	for _, t := range tasks {
		if t.Scope != scope.id {
			o.retire(tasks)
			return
		}
	}
	view := "notLoaded"
	for _, t := range tasks {
		if t.Client != "" {
			view = "summary"
			break
		}
	}
	var history struct {
		Data []codexObservedTurn `json:"data"`
	}
	if rpc.call(ctx, "thread/turns/list", map[string]any{"threadId": thread, "sortDirection": "desc", "itemsView": view, "limit": appServerGatewayThreadTurnsMaxLimit}, &history) != nil || len(history.Data) == 0 {
		o.note("history_unavailable")
		return
	}
	o.applyHistory(tasks, history.Data, read.Thread.CWD, current.readOnly)
}

func (o *codexNotificationObserver) retire(tasks []codexTask) {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.reason = "scope_changed"
	for _, t := range tasks {
		if o.pending[t.codexTaskKey] == t {
			delete(o.pending, t.codexTaskKey)
			o.changedLocked()
		}
	}
}

func (o *codexNotificationObserver) applyHistory(tasks []codexTask, history []codexObservedTurn, cwd string, readOnly bool) {
	// 同线程的只读结果来自同一张快照。先按 clientId 把已消费的排队项映射到
	// 回合，再按上游降序结算，避免断线期间连续结束的多轮产生多条提醒。
	positions := make(map[codexTaskKey]int)
	thread := tasks[0].Thread
	for i, turn := range history {
		if turn.ID == "" {
			continue
		}
		positions[codexTaskKey{Thread: thread, Turn: turn.ID}] = i
		for _, item := range turn.Items {
			if item.Type == "userMessage" && item.ClientID != "" {
				positions[codexTaskKey{Thread: thread, Client: item.ClientID}] = i
			}
		}
	}
	sort.Slice(tasks, func(i, j int) bool { return positions[tasks[i].codexTaskKey] > positions[tasks[j].codexTaskKey] })
	o.mu.Lock()
	defer o.mu.Unlock()
	for _, t := range tasks {
		if o.pending[t.codexTaskKey] != t {
			continue
		}
		idx, found := positions[t.codexTaskKey]
		if !found {
			o.reason = "turn_unverified"
			continue
		}
		turn := history[idx]
		key := codexTaskKey{Thread: thread, Turn: turn.ID}
		if t.Client != "" {
			o.consumeLocked(t.codexTaskKey)
			t.codexTaskKey = key
			if _, seen := o.consumed[key]; seen {
				continue
			}
			if _, exists := o.pending[key]; !exists {
				o.pending[key] = t
				o.changedLocked()
			}
		}
		event := ""
		switch turn.Status {
		case "inProgress":
			continue
		case "completed":
			event = pushbridge.EventTurnCompleted
		case "interrupted":
			event = pushbridge.EventTurnInterrupted
		case "failed":
			event = pushbridge.EventTurnFailed
		default:
			o.reason = "turn_unverified"
			continue
		}
		ended := time.Unix(turn.Completed, 0)
		if turn.Completed <= 0 || ended.Unix() < t.Since.Unix() || ended.After(time.Now()) {
			o.reason = "completion_time_unverified"
			continue
		}
		intermediate := idx > 0 || t.superseded
		// 刚从队列移出的用户项可能还没出现在历史里。等待下一次只读核对，
		// 不能凭客户端标识缺失就把唯一的完成事件记为已静默。
		unresolved := false
		for k := range o.pending {
			if k.Thread == thread && k.Client != "" {
				if _, matched := positions[k]; !matched {
					unresolved = true
					break
				}
			}
		}
		if unresolved && !intermediate {
			o.reason = "queue_unverified"
			continue
		}
		message := pushbridge.Message{
			Runtime: appServerRuntimeCodexID, ThreadID: thread, MessageID: "turn:" + turn.ID, Event: event,
			ProjectID: t.Scope, ScopeID: t.Scope, CWD: cwd, ReadOnly: readOnly || t.ReadOnly,
			Intermediate: intermediate, CompletedAt: ended,
		}
		o.consumeLocked(key)
		if intermediate {
			o.suppressed++
		}
		o.reconciled++
		o.reason = ""
		if delivery := o.router.push.PrepareMessage(message); delivery != nil {
			o.router.push.Dispatch(delivery, pushDecideTimeout)
		}
	}
}
