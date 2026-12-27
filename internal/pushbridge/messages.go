package pushbridge

import (
	"context"
	"strings"
	"time"
)

const (
	EventTurnCompleted   = "turn.completed"
	EventTurnFailed      = "turn.failed"
	EventTurnInterrupted = "turn.interrupted"
	// RuntimeDeepSeek 只投递回合终态；DeepSeek 没有 holder.waiting 语义。
	RuntimeDeepSeek = "deepseek"
	messageTTL      = routeTTL
	maxMessages     = maxRoutes
)

func isTerminalEvent(event string) bool {
	return event == EventTurnCompleted || event == EventTurnFailed || event == EventTurnInterrupted
}

// Message 只保留打开任务所需的本机路由。正文和错误详情不进入推送。
// ScopeID/CWD/ReadOnly 是推送时从线程授权记录截下的快照：agentd 重启后授权缓存
// 为空，定位时要靠它们按当前作用域配置重新推导线程授权。
type Message struct {
	// 同会话还有已知后续回合时，不把这轮误报为最终结果。仅参与本机筛选。
	Intermediate bool `json:"-"`
	// 仅在历史核对时填写。时间无法确认的历史不进入 PrepareMessage。
	CompletedAt time.Time `json:"-"`
	Runtime     string
	ThreadID    string
	ProjectID   string
	ScopeID     string
	CWD         string
	ReadOnly    bool
	MessageID   string `json:"message_id,omitempty"`
	Event       string
}

// PrepareMessage 按 runtime/thread/message identity 去重。错误事件和随后的失败终态
// 属于同一轮，不能弹两次；等待状态的同一 episode 也只弹一次。
func (m *Manager) PrepareMessage(message Message) PreparedDelivery {
	if !m.Enabled() || strings.TrimSpace(message.ThreadID) == "" || strings.TrimSpace(message.MessageID) == "" {
		return nil
	}
	switch message.Runtime {
	case "codex", "claude", RuntimeDeepSeek:
	default:
		return nil
	}
	switch message.Event {
	case EventTurnCompleted, EventTurnFailed, EventTurnInterrupted:
	case EventHolderWaiting:
		if message.Runtime != "claude" {
			return nil
		}
	default:
		return nil
	}
	devices := make([]Device, 0, MaxDevices)
	active := m.devices.Active()
	if len(active) == 0 {
		m.stats.count("no_receiver")
	}
	if message.Intermediate {
		m.stats.count("intermediate")
	}
	for _, device := range active {
		if device.acceptsMessage(message) {
			devices = append(devices, device)
		}
	}
	if len(devices) == 0 && (!message.Intermediate || len(active) == 0) {
		return nil
	}
	id, err := randomActionID()
	if err != nil {
		return nil
	}
	now := m.now()
	record := LocateRecord{
		ID:        id,
		Kind:      RouteKindMessage,
		Runtime:   message.Runtime,
		ThreadID:  message.ThreadID,
		ProjectID: message.ProjectID,
		ScopeID:   message.ScopeID,
		CWD:       message.CWD,
		ReadOnly:  message.ReadOnly,
		MessageID: message.MessageID,
		Event:     message.Event,
		CreatedAt: now,
		ExpiresAt: now.Add(messageTTL),
	}
	for _, device := range devices {
		record.DeviceIDs = append(record.DeviceIDs, device.ID)
		if device.SubscriptionID != "" {
			if record.Subscriptions == nil {
				record.Subscriptions = make(map[string]string)
			}
			record.Subscriptions[device.ID] = device.SubscriptionID
		}
	}
	// 去重覆盖重启前落盘的记录：同一 turn 在 agentd 重启后不会再推第二次。
	if !m.routes.Insert(now, record) {
		m.stats.count("duplicate")
		return nil
	}
	if len(devices) == 0 {
		// 中间结果也记入去重表，但不授权任何设备定位。下次 Flush 一并落盘，
		// 避免队列清空后重播旧终态时再次弹出。
		return nil
	}
	// 仅复用投递数据形状，不把消息放进 ActionStore，因而不能用它执行允许/拒绝。
	delivery := Action{ID: id, Runtime: message.Runtime, ThreadID: message.ThreadID, ExpiresAt: record.ExpiresAt}
	return func(ctx context.Context) {
		// 落盘放在投递 goroutine 里：入站网关帧只承担内存插入，不等磁盘。
		m.routes.Flush()
		m.fanout(ctx, delivery, message.Event, devices)
	}
}

// HasRecordedTurn 查询所有连接共享的终态记录，沿用投递去重的身份和有效期。
// 未投递的中间结果也算已结束，不要求记录中有可定位的设备。
func (m *Manager) HasRecordedTurn(runtime, threadID, turnID string) bool {
	key := LocateRecord{Kind: RouteKindMessage, Runtime: runtime, ThreadID: threadID, MessageID: "turn:" + turnID}
	return m.routes.hasTerminal(m.now(), key)
}

func (m *Manager) MessageRoute(id, deviceID string) (Message, bool) {
	record, outcome := m.LocateRoute(id, deviceID)
	if outcome != OutcomeProceed || record.Kind != RouteKindMessage {
		return Message{}, false
	}
	return Message{
		Runtime:   record.Runtime,
		ThreadID:  record.ThreadID,
		ProjectID: record.ProjectID,
		ScopeID:   record.ScopeID,
		CWD:       record.CWD,
		ReadOnly:  record.ReadOnly,
		MessageID: record.effectiveMessageID(),
		Event:     record.Event,
	}, true
}

// LocateRoute 同时服务回复提醒与审批提醒的「打开任务」。它只做定位：审批是否
// 还能操作由 ActionStore 单独回答，已落定的审批照样能定位到它的会话。
// 设备既要在记录的签发快照里，也要仍处于注册状态 —— 推送后注销的设备不再
// 被服务，推送后才注册的设备也拿不到别人的通知。
func (m *Manager) LocateRoute(id, deviceID string) (LocateRecord, Outcome) {
	return m.LocateRouteForTicket(id, deviceID, "")
}

// LocateRouteForTicket 对 v2 同时核对原接收端订阅和当前票据，允许连续订阅中的正常续签。
func (m *Manager) LocateRouteForTicket(id, deviceID, proof string) (LocateRecord, Outcome) {
	if !m.Enabled() {
		return LocateRecord{}, OutcomeNotFound
	}
	record, ok := m.routes.Get(id)
	if !ok {
		return LocateRecord{}, OutcomeNotFound
	}
	if !m.now().Before(record.ExpiresAt) {
		return LocateRecord{}, OutcomeGone
	}
	device, ok := m.devices.Get(deviceID)
	if !record.allowsDevice(deviceID) || !ok || device.Paused {
		return LocateRecord{}, OutcomeForbidden
	}
	subscription := record.Subscriptions[deviceID]
	if subscription != "" && subscription != device.SubscriptionID {
		return LocateRecord{}, OutcomeForbidden
	}
	if device.Version > 0 && (subscription == "" || !device.holds(proof)) {
		return LocateRecord{}, OutcomeForbidden
	}
	record.Protected = device.Version > 0
	return record, OutcomeProceed
}

func (m *Manager) deviceActive(deviceID string) bool {
	if deviceID == "" {
		return false
	}
	for _, device := range m.devices.Active() {
		if device.ID == deviceID {
			return true
		}
	}
	return false
}
