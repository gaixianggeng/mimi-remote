package httpapi

import (
	"encoding/json"
	"strings"

	"github.com/gorilla/websocket"
)

type brokerQueuedMessageKey struct {
	threadID string
	clientID string
}

type brokerQueuedMessage struct {
	pendingAttempts int
	// 已接收或结果未知的逻辑消息仍需订阅。相同客户端消息 ID 的后续尝试失败时保留订阅。
	mayBeQueued bool
}

type brokerQueuedAttempt struct {
	requestID string
	key       brokerQueuedMessageKey
	message   *brokerQueuedMessage
}

func (b *codexGatewayBroker) trackQueuedTurn(frame *appServerGatewayFrame) (func(), *appServerGatewayPolicyError) {
	var params struct {
		ThreadID string `json:"threadId"`
		ClientID string `json:"clientUserMessageId"`
	}
	requestID := gatewayRequestIDKey(frame.ID)
	if json.Unmarshal(frame.Params, &params) != nil || params.ThreadID == "" || params.ClientID == "" || requestID == "" {
		return nil, nil
	}
	key := brokerQueuedMessageKey{threadID: params.ThreadID, clientID: params.ClientID}

	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: "app-server gateway 连接已关闭"}
	}
	message := b.queuedTurns[key]
	// 沿用网关在途请求上限。已回执且未开始的逻辑消息仍占用订阅名额。
	// 超限时在写入上游前拒绝新请求，保留已登记的消息。
	if len(b.queuedAttempts) >= appServerGatewayPendingClientRequestMax ||
		(message == nil && len(b.queuedTurns) >= appServerGatewayPendingClientRequestMax) {
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: "gateway 等待开始的排队消息过多，请稍后重试"}
	}
	if b.queuedAttempts[requestID] != nil {
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: "app-server request id 重复：同 id 的排队请求仍在等待上游响应"}
	}
	if message == nil {
		message = &brokerQueuedMessage{}
		if b.queuedTurns == nil {
			b.queuedTurns = map[brokerQueuedMessageKey]*brokerQueuedMessage{}
		}
		b.queuedTurns[key] = message
	}
	if b.queuedAttempts == nil {
		b.queuedAttempts = map[string]*brokerQueuedAttempt{}
	}
	attempt := &brokerQueuedAttempt{requestID: requestID, key: key, message: message}
	message.pendingAttempts++
	b.queuedAttempts[requestID] = attempt
	return func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		b.finishQueuedAttemptLocked(attempt, false)
	}, nil
}

// finishQueuedAttemptLocked 只结束本次写入。按对象核对归属，避免旧回滚误删
// 复用 RPC ID 的新请求，也避免旧回执清除相同消息 ID 的新登记。
func (b *codexGatewayBroker) finishQueuedAttemptLocked(attempt *brokerQueuedAttempt, mayBeQueued bool) {
	if b.queuedAttempts[attempt.requestID] != attempt {
		return
	}
	delete(b.queuedAttempts, attempt.requestID)
	message := attempt.message
	message.pendingAttempts--
	message.mayBeQueued = message.mayBeQueued || mayBeQueued
	if !message.mayBeQueued && message.pendingAttempts == 0 && b.queuedTurns[attempt.key] == message {
		delete(b.queuedTurns, attempt.key)
	}
}

type brokerQueueReplyFieldPresent bool

func (present *brokerQueueReplyFieldPresent) UnmarshalJSON([]byte) error {
	*present = true
	return nil
}

// observeQueuedResponse 在网关释放请求 ID 或丢弃迟到响应前处理回执。
// 仅格式完整且不带 result 的 RPC 错误用于判定提交被拒绝。
func (b *codexGatewayBroker) observeQueuedResponse(messageType int, payload []byte) bool {
	if messageType != websocket.TextMessage {
		return false
	}
	b.mu.Lock()
	hasAttempts := len(b.queuedAttempts) != 0
	b.mu.Unlock()
	if !hasAttempts {
		return false
	}
	var frame struct {
		ID     *json.RawMessage             `json:"id"`
		Method string                       `json:"method"`
		Result brokerQueueReplyFieldPresent `json:"result"`
		Error  json.RawMessage              `json:"error"`
	}
	if json.Unmarshal(payload, &frame) != nil || frame.ID == nil || strings.TrimSpace(frame.Method) != "" {
		return false
	}
	requestID := gatewayRequestIDKey(frame.ID)
	rejected := !bool(frame.Result) && isValidJSONRPCErrorObject(frame.Error)
	b.mu.Lock()
	defer b.mu.Unlock()
	attempt := b.queuedAttempts[requestID]
	if attempt == nil {
		return false
	}
	b.finishQueuedAttemptLocked(attempt, !rejected)
	return rejected
}

// 一条终态可能从多个连接到达。先拍下所有相关连接，再逐个查看同一线程的
// 后续工作。通知不修改队列，真正的归账仍由 observeQueuedTurn 负责。
func (r *Router) hasFollowingTurn(frame *appServerGatewayFrame, threadID, turnID string) bool {
	r.codexBrokerMu.Lock()
	brokers := make([]*codexGatewayBroker, 0, len(r.codexBrokers))
	for _, b := range r.codexBrokers {
		brokers = append(brokers, b)
	}
	r.codexBrokerMu.Unlock()
	var queued, active []string
	for _, b := range brokers {
		b.mu.Lock()
		if !b.closed {
			for key := range b.activeTurns {
				if key.threadID == threadID && key.turnID != "" && key.turnID != turnID {
					active = append(active, key.turnID)
				}
			}
			for key, message := range b.queuedTurns {
				if key.threadID == threadID && message.mayBeQueued {
					queued = append(queued, key.clientID)
				}
			}
		}
		b.mu.Unlock()
	}
	// 各连接独立消费事件。慢连接可能仍把上一轮列为活跃，先排除其他连接
	// 已记录的终态（包括未投递的中间结果）。查去重表时不持有连接锁。
	for _, id := range active {
		if r.push == nil || !r.push.HasRecordedTurn(appServerRuntimeCodexID, threadID, id) {
			return true
		}
	}
	if len(queued) == 0 {
		return false
	}
	// 最后一轮可能直到完成帧才首次出现对应的 clientId。
	var params queuedTurnParams
	if json.Unmarshal(frame.Params, &params) != nil {
		return true
	}
	consumed := make(map[string]bool)
	for _, item := range append(params.Turn.Items, params.Item) {
		if item.Type == "userMessage" {
			consumed[item.ClientID] = true
		}
	}
	for _, id := range queued {
		if !consumed[id] {
			return true
		}
	}
	return false
}

type queuedUserItem struct {
	Type     string `json:"type"`
	ClientID string `json:"clientId"`
}

type queuedTurnParams struct {
	ThreadID string         `json:"threadId"`
	TurnID   string         `json:"turnId"`
	Item     queuedUserItem `json:"item"`
	Turn     struct {
		ID    string           `json:"id"`
		Items []queuedUserItem `json:"items"`
	} `json:"turn"`
}

func (b *codexGatewayBroker) observeQueuedTurn(frame *appServerGatewayFrame) {
	if frame.ID != nil {
		return
	}
	var params queuedTurnParams
	method := strings.TrimSpace(frame.Method)
	switch method {
	case "thread/closed", "item/started", "item/completed", "turn/started", "turn/completed":
	default:
		return
	}
	if json.Unmarshal(frame.Params, &params) != nil || params.ThreadID == "" {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.queuedTurns) == 0 {
		return
	}
	if method == "thread/closed" {
		for key := range b.queuedTurns {
			if key.threadID == params.ThreadID {
				delete(b.queuedTurns, key)
			}
		}
		return
	}
	start := func(item queuedUserItem) {
		if item.Type != "userMessage" || item.ClientID == "" {
			return
		}
		key := brokerQueuedMessageKey{threadID: params.ThreadID, clientID: item.ClientID}
		if b.queuedTurns[key] == nil {
			return
		}
		// 在同一临界区把订阅交给活跃回合，覆盖匹配事件早于排队回执的情况。
		if method != "turn/completed" {
			turnID := params.TurnID
			if turnID == "" {
				turnID = params.Turn.ID
			}
			b.activateTurnLocked(key.threadID, turnID)
		}
		delete(b.queuedTurns, key)
	}
	start(params.Item)
	for _, item := range params.Turn.Items {
		start(item)
	}
}
