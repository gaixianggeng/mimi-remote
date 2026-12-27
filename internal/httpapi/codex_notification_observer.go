package httpapi

import (
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
)

// 一个 Router 只有一份接收事实。连接的 queuedTurns 负责维持订阅，不能用
// 慢连接尚未更新的订阅状态覆盖另一条连接已经消费过的 clientId。
type codexNotificationObserver struct {
	router *Router
	path   string
	cancel context.CancelFunc
	done   chan struct{}
	dirty  chan struct{}

	mu         sync.Mutex
	seq        uint64
	pending    map[codexTaskKey]codexTask
	consumed   map[codexTaskKey]time.Time
	reason     string
	reconciled int
	suppressed int
}

const (
	codexPendingLimit    = 256
	codexConsumedLimit   = 4096
	codexPendingFilename = "push-codex-pending.json"
)

type codexTaskKey struct {
	Thread string `json:"thread_id"`
	Turn   string `json:"turn_id,omitempty"`
	Client string `json:"client_id,omitempty"`
}

// 只持久化未结束的身份和授权引用，不记录目录、输入输出或投递状态。
type codexTask struct {
	codexTaskKey
	Scope       string    `json:"scope_id"`
	Since       time.Time `json:"since"`
	Started     int64     `json:"started_at,omitempty"`
	ReadOnly    bool      `json:"read_only,omitempty"`
	seq         uint64
	check       bool
	identified  bool
	superseded  bool
	lastChecked time.Time
}

// 同一进程内按记录顺序比较，避免 Windows 粗粒度时钟或校时导致同毫秒事件顺序失真。
func (t codexTask) observedBefore(other codexTask) bool {
	if t.seq > 0 && other.seq > 0 {
		return t.seq < other.seq
	}
	return !t.Since.IsZero() && t.Since.Before(other.Since)
}

type codexObservedTurn struct {
	ID        string           `json:"id"`
	Status    string           `json:"status"`
	Started   int64            `json:"startedAt"`
	Completed int64            `json:"completedAt"`
	Items     []queuedUserItem `json:"items"`
}

func newCodexNotificationObserver(r *Router, configPath string) *codexNotificationObserver {
	o := &codexNotificationObserver{
		router: r, pending: make(map[codexTaskKey]codexTask), consumed: make(map[codexTaskKey]time.Time),
	}
	if r.codexGatewayBrokerEnabled() && configPath != "" {
		o.path = filepath.Join(filepath.Dir(configPath), codexPendingFilename)
		o.dirty = make(chan struct{}, 1)
		o.done = make(chan struct{})
		o.load()
		ctx, cancel := context.WithCancel(context.Background())
		o.cancel = cancel
		go o.run(ctx, len(o.pending) > 0)
	}
	return o
}

func (o *codexNotificationObserver) close() {
	if o != nil && o.cancel != nil {
		o.cancel()
		<-o.done
	}
}

func (r *Router) codexObservationStatus() map[string]any {
	mode, reason := "auto", ""
	switch {
	case !r.cfg.Codex.IsEnabled():
		mode, reason = "online_only", "runtime_disabled"
	case !r.codexGatewayBrokerEnabled():
		mode, reason = "online_only", "broker_disabled"
	case r.cfg.AppServer.ApprovalBroker != nil:
		mode = "enabled"
	}
	r.codexBrokerMu.Lock()
	detached := 0
	for _, b := range r.codexBrokers {
		b.mu.Lock()
		if b.detachedLocked() {
			detached++
		}
		b.mu.Unlock()
	}
	r.codexBrokerMu.Unlock()
	pending, reconciled, suppressed := 0, 0, 0
	if o := r.codexNotifications; o != nil {
		o.mu.Lock()
		if reason == "" {
			reason = o.reason
		}
		pending, reconciled, suppressed = len(o.pending), o.reconciled, o.suppressed
		o.mu.Unlock()
	}
	return map[string]any{"mode": mode, "reason": reason, "detached": detached, "pending": pending, "reconciled": reconciled, "suppressed": suppressed}
}

func (o *codexNotificationObserver) note(reason string) {
	if o != nil {
		o.mu.Lock()
		o.reason = reason
		o.mu.Unlock()
	}
}

func (o *codexNotificationObserver) requestSnapshot() {
	o.mu.Lock()
	defer o.mu.Unlock()
	if len(o.pending) > 0 {
		o.changedLocked()
	}
}

func (o *codexNotificationObserver) changedLocked() {
	select {
	case o.dirty <- struct{}{}:
	default:
	}
}

func (o *codexNotificationObserver) consumeLocked(k codexTaskKey) {
	if _, ok := o.pending[k]; ok {
		delete(o.pending, k)
		o.changedLocked()
	}
	if _, ok := o.consumed[k]; ok {
		return
	}
	if len(o.consumed) >= codexConsumedLimit {
		var oldest codexTaskKey
		var when time.Time
		for key, t := range o.consumed {
			if when.IsZero() || t.Before(when) {
				oldest, when = key, t
			}
		}
		delete(o.consumed, oldest)
	}
	o.consumed[k] = time.Now()
}

// 慢连接可能漏掉了另一连接收到的完成帧。只清理确已消耗的订阅，
// 有其他连接看到开始时先转移到运行回合，避免丢失最后一个上游。
func (b *codexGatewayBroker) removeCompletedLocked() {
	if b.router == nil || b.router.codexNotifications == nil || (len(b.activeTurns) == 0 && len(b.queuedTurns) == 0) {
		return
	}
	o := b.router.codexNotifications
	o.mu.Lock()
	defer o.mu.Unlock()
	for k := range b.activeTurns {
		if _, done := o.consumed[codexTaskKey{Thread: k.threadID, Turn: k.turnID}]; done {
			delete(b.activeTurns, k)
		}
	}
	for k := range b.queuedTurns {
		if _, done := o.consumed[codexTaskKey{Thread: k.threadID, Client: k.clientID}]; done {
			delete(b.queuedTurns, k)
			for task := range o.pending {
				if task.Thread == k.threadID && task.Turn != "" {
					b.activateTurnLocked(k.threadID, task.Turn)
				}
			}
		}
	}
}

func (o *codexNotificationObserver) trackLocked(k codexTaskKey, route threadRouteFacts, started int64, check bool) {
	if o.path == "" {
		// 显式关闭后台观察时没有巡检协程。
		for key, prev := range o.pending {
			if time.Since(prev.Since) > codexGatewayBrokerDetachTTL {
				delete(o.pending, key)
			}
		}
	}
	if _, used := o.consumed[k]; used {
		return
	}
	if route.scopeID == "" || len(route.scopeID) > 512 || len(k.Thread) > 512 || len(k.Turn) > 512 || len(k.Client) > 512 {
		o.reason = "identity_unavailable"
		return
	}
	if prev, ok := o.pending[k]; ok {
		if prev.Scope != route.scopeID {
			o.reason = "scope_changed"
			return
		}
		prev.check = prev.check || check
		if prev.Started == 0 && started > 0 {
			prev.Started = started
			o.changedLocked()
		}
		o.pending[k] = prev
		return
	}
	if len(o.pending) >= codexPendingLimit {
		o.reason = "task_capacity"
		return
	}
	o.seq++
	o.pending[k] = codexTask{
		codexTaskKey: k, Scope: route.scopeID, ReadOnly: route.readOnly,
		Since: time.Now().UTC(), Started: started, seq: o.seq, check: check,
	}
	o.changedLocked()
}

func (o *codexNotificationObserver) consumeItemsLocked(thread string, items []queuedUserItem) bool {
	matched := false
	for _, item := range items {
		if item.Type == "userMessage" && item.ClientID != "" && len(item.ClientID) <= 512 {
			o.consumeLocked(codexTaskKey{Thread: thread, Client: item.ClientID})
			matched = true
		}
	}
	return matched
}

func (o *codexNotificationObserver) observeTurnLocked(thread string, turn codexObservedTurn, route threadRouteFacts, check bool) {
	k := codexTaskKey{Thread: thread, Turn: turn.ID}
	matched := o.consumeItemsLocked(thread, turn.Items)
	o.trackLocked(k, route, turn.Started, check)
	if cur, exists := o.pending[k]; exists && matched {
		cur.identified = true
		o.pending[k] = cur
	}
}

// 仅处理已经过运行时和线程鉴权的请求回执。未知回执可以让 broker 继续观察，
// 但只有匹配用户项的 ACK 才能把本轮标为队列的中间结果。
func (p *appServerGatewayPolicy) observeCodexReceipt(req appServerGatewayPendingClientRequest, frame *appServerGatewayFrame) {
	if req.notificationThread == "" || len(frame.Error) != 0 || p.router == nil || p.router.codexNotifications == nil {
		return
	}
	thread := req.notificationThread
	route := p.threadRouteFacts(thread)
	if route.runtime != appServerRuntimeCodexID || route.subagent {
		return
	}
	var result struct {
		Turn   codexObservedTurn `json:"turn"`
		Thread struct {
			ID     string              `json:"id"`
			Parent string              `json:"parentThreadId"`
			Turns  []codexObservedTurn `json:"turns"`
		} `json:"thread"`
		Submission struct {
			ID     string `json:"id"`
			Client string `json:"clientUserMessageId"`
		} `json:"queuedSubmission"`
	}
	if json.Unmarshal(frame.Result, &result) != nil {
		return
	}
	o := p.router.codexNotifications
	o.mu.Lock()
	defer o.mu.Unlock()
	switch req.method {
	case "thread/queue/add":
		if req.notificationClient != "" && result.Submission.ID != "" && result.Submission.Client == req.notificationClient {
			o.trackLocked(codexTaskKey{Thread: thread, Client: req.notificationClient}, route, 0, false)
		}
	case "turn/start":
		if result.Turn.ID != "" && result.Turn.Status == "inProgress" {
			o.observeTurnLocked(thread, result.Turn, route, false)
		}
	case "thread/resume", "thread/read":
		if result.Thread.ID != thread || result.Thread.Parent != "" {
			return
		}
		for _, turn := range result.Thread.Turns {
			if turn.Status == "inProgress" && turn.ID != "" {
				o.observeTurnLocked(thread, turn, route, false)
			}
		}
	}
}

// Notification 路径与 query 回执共用同一把锁。终态事件经受理后先标记消费，
// 迟到的启动回执不能重新建立观察。错误通知缺少终态证据，留待只读核对。
func (p *appServerGatewayPolicy) observeCodexProgress(frame *appServerGatewayFrame) {
	method := strings.TrimSpace(frame.Method)
	switch method {
	case "turn/started", "item/started", "item/completed", "error":
	default:
		return
	}
	var params struct {
		Thread string            `json:"threadId"`
		TurnID string            `json:"turnId"`
		Item   queuedUserItem    `json:"item"`
		Turn   codexObservedTurn `json:"turn"`
		Retry  bool              `json:"willRetry"`
	}
	if json.Unmarshal(frame.Params, &params) != nil || params.Thread == "" || params.Retry {
		return
	}
	if strings.HasPrefix(method, "item/") && params.Item.Type != "userMessage" {
		return
	}
	route := p.threadRouteFacts(params.Thread)
	if route.runtime != appServerRuntimeCodexID || route.subagent {
		return
	}
	id := firstNonEmpty(params.Turn.ID, params.TurnID)
	if id == "" {
		return
	}
	o := p.router.codexNotifications
	o.mu.Lock()
	defer o.mu.Unlock()
	params.Turn.ID = id
	params.Turn.Items = append(params.Turn.Items, params.Item)
	o.observeTurnLocked(params.Thread, params.Turn, route, method == "error")
}

func (o *codexNotificationObserver) settleLive(frame *appServerGatewayFrame, m *pushbridge.Message, route threadRouteFacts) bool {
	var info struct {
		Item queuedUserItem    `json:"item"`
		Turn codexObservedTurn `json:"turn"`
	}
	if json.Unmarshal(frame.Params, &info) != nil {
		return false
	}
	key := codexTaskKey{Thread: m.ThreadID, Turn: strings.TrimPrefix(m.MessageID, "turn:")}
	o.mu.Lock()
	defer o.mu.Unlock()
	identified := o.consumeItemsLocked(key.Thread, append(info.Turn.Items, info.Item))
	if _, seen := o.consumed[key]; seen {
		return false
	}
	current := o.pending[key]
	if current.Scope != "" && current.Scope != route.scopeID {
		o.reason = "scope_changed"
		return false
	}
	m.Intermediate = current.superseded
	uncertain := false
	started := info.Turn.Started
	if started == 0 {
		started = current.Started
	}
	for k, t := range o.pending {
		if k.Thread != key.Thread || k == key {
			continue
		}
		switch {
		case k.Client != "":
			// 本轮用户项尚未出现时，排队项可能就是本轮自己。
			if identified || current.identified || current.observedBefore(t) {
				m.Intermediate = true
			} else {
				uncertain = true
			}
		case started > 0 && t.Started > started:
			m.Intermediate = true
		case t.Started > 0 && t.Started < started:
			// 下一轮先抵达终态，尚未收尾的较旧轮次也必须保持静默。
			t.superseded = true
			o.pending[k] = t
		default:
			uncertain = true
		}
	}
	if uncertain && !m.Intermediate && o.path != "" {
		// 两个活跃快照不能单凭到达顺序判断新旧。等历史按回合顺序核对，
		// 不提前写入永久去重记录。显式关闭后台观察时只依据在线确证的队列。
		o.trackLocked(key, route, started, true)
		o.reason = "order_unconfirmed"
		return false
	}
	o.consumeLocked(key)
	if m.Intermediate {
		o.suppressed++
	}
	return true
}
