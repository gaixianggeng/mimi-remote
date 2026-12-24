package httpapi

import (
	"encoding/json"
	"strings"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
)

const (
	notificationResultLimit = 32
	notificationResultTTL   = time.Hour
)

type notificationResultKey struct {
	runtime, thread, turn, scope, cwd string
}

type notificationResult struct {
	TurnID string `json:"turn_id"`
	ItemID string `json:"item_id,omitempty"`
	Text   string `json:"text,omitempty"`
}

// 正文只在网关内存里。即使 turn/completed 不带 items，也要等同一轮终态通过
// 通知去重后才能发布，不能从推送、定位记录或未结束的流中读取正文。
type notificationResultCache struct {
	mu      sync.Mutex
	entries map[notificationResultKey]*notificationAnswer
}

type notificationAnswer struct {
	result    notificationResult
	completed bool
	expires   time.Time
	timer     *time.Timer
}

func (c *notificationResultCache) removeLocked(key notificationResultKey) {
	if e := c.entries[key]; e != nil {
		e.timer.Stop()
		delete(c.entries, key)
	}
}

func (c *notificationResultCache) clear() {
	c.mu.Lock()
	defer c.mu.Unlock()
	for k := range c.entries {
		c.removeLocked(k)
	}
}

type notificationAnswerItem struct {
	ID        string            `json:"id"`
	Type      string            `json:"type"`
	Phase     string            `json:"phase"`
	Text      string            `json:"text"`
	Questions []json.RawMessage `json:"questions"`
}

func (c *notificationResultCache) observe(key notificationResultKey, item *notificationAnswerItem, completed bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	previous := c.entries[key]
	if previous != nil && previous.completed {
		return
	}
	if item == nil {
		if previous != nil {
			previous.completed = completed
		}
		return
	}
	// Claude 的最后一条消息没有 phase。后续工具或新消息必须使早先的候选失效。
	c.removeLocked(key)
	if item.Type != "agentMessage" || len(item.Questions) != 0 ||
		(item.Phase != "final_answer" && !(key.runtime == "claude" && item.Phase == "")) ||
		len(item.Text) > 32<<10 || strings.TrimSpace(item.Text) == "" || len(item.ID) > 512 || strings.TrimSpace(item.ID) == "" {
		return
	}
	if c.entries == nil {
		c.entries = make(map[notificationResultKey]*notificationAnswer)
	}
	if len(c.entries) >= notificationResultLimit {
		var oldest notificationResultKey
		for k, v := range c.entries {
			if c.entries[oldest] == nil || v.expires.Before(c.entries[oldest].expires) {
				oldest = k
			}
		}
		c.removeLocked(oldest)
	}
	e := &notificationAnswer{
		result:    notificationResult{TurnID: key.turn, ItemID: item.ID, Text: item.Text},
		completed: completed, expires: time.Now().Add(notificationResultTTL),
	}
	c.entries[key] = e
	e.timer = time.AfterFunc(notificationResultTTL, func() {
		c.mu.Lock()
		defer c.mu.Unlock()
		if c.entries[key] == e {
			delete(c.entries, key)
		}
	})
}

func (r *Router) hasResultReceiver() bool {
	for _, d := range r.push.Devices().Active() {
		if d.Version > 0 {
			return true
		}
	}
	return false
}

func (p *appServerGatewayPolicy) captureNotificationAnswer(runtime string, raw json.RawMessage) {
	if runtime != appServerRuntimeCodexID && runtime != "claude" {
		return
	}
	var params struct {
		Thread string                 `json:"threadId"`
		Turn   string                 `json:"turnId"`
		Item   notificationAnswerItem `json:"item"`
	}
	if json.Unmarshal(raw, &params) != nil || params.Turn == "" || len(params.Turn) > 512 {
		return
	}
	t, ok := p.allowedThread(params.Thread)
	if !ok || t.pushSeededOnly || t.cwdMissing || t.readOnlySubagent || !p.router.hasResultReceiver() {
		return
	}
	key := notificationResultKey{runtime, params.Thread, params.Turn, t.scopeID, t.cwd}
	p.router.resultPreviews.observe(key, &params.Item, false)
}

func (p *appServerGatewayPolicy) completeNotificationAnswer(m pushbridge.Message, raw json.RawMessage) {
	var params struct {
		Turn struct {
			Status string                   `json:"status"`
			Items  []notificationAnswerItem `json:"items"`
		} `json:"turn"`
	}
	t, ok := p.allowedThread(m.ThreadID)
	if !ok || t.pushSeededOnly || t.cwdMissing || t.readOnlySubagent || t.cwd != m.CWD || t.scopeID != m.ScopeID ||
		!p.router.hasResultReceiver() || json.Unmarshal(raw, &params) != nil || params.Turn.Status != "completed" {
		return
	}
	key := notificationResultKey{m.Runtime, m.ThreadID, strings.TrimPrefix(m.MessageID, "turn:"), m.ScopeID, m.CWD}
	if len(key.turn) > 512 {
		return
	}
	var item *notificationAnswerItem
	if n := len(params.Turn.Items); n > 0 {
		item = &params.Turn.Items[n-1]
	}
	p.router.resultPreviews.observe(key, item, true)
}

func (r *Router) notificationResult(record pushbridge.LocateRecord) (notificationResult, bool) {
	turn, ok := strings.CutPrefix(record.MessageID, "turn:")
	if !ok || turn == "" || len(turn) > 512 || record.Kind != pushbridge.RouteKindMessage || record.Event != pushbridge.EventTurnCompleted ||
		(record.Runtime != appServerRuntimeCodexID && record.Runtime != "claude") {
		return notificationResult{}, false
	}
	t, ok := r.gatewayThread(record.Runtime, record.ThreadID)
	if !ok || t.pushSeededOnly || t.readOnlySubagent || t.cwdMissing || t.id != record.ThreadID ||
		t.runtimeID != record.Runtime || t.cwd != record.CWD || t.scopeID == "" || t.scopeID != record.ScopeID {
		return notificationResult{}, false
	}
	if scope, valid := r.gatewayScopeForPath(t.cwd); !valid || scope.id != t.scopeID {
		return notificationResult{}, false
	}
	key := notificationResultKey{record.Runtime, t.id, turn, t.scopeID, t.cwd}
	c := &r.resultPreviews
	c.mu.Lock()
	defer c.mu.Unlock()
	if e := c.entries[key]; e != nil && e.completed && time.Now().Before(e.expires) {
		return e.result, true
	}
	return notificationResult{TurnID: turn}, true
}
