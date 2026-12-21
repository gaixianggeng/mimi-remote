package httpapi

import (
	"encoding/json"
	"strings"

	"github.com/gorilla/websocket"
)

// 空 turnID 表示旧通知或 resume 已确认线程活跃，但未提供具体回合。
type brokerTurnKey struct {
	threadID string
	turnID   string
}

type brokerStartingTurn struct {
	threadID string
	method   string
	observed bool
	ended    map[string]struct{}
	overflow bool
}

const brokerStartingTurnEvidenceLimit = 16

func (b *codexGatewayBroker) trackTurnRequest(frame *appServerGatewayFrame, method string) (func(), *appServerGatewayPolicyError) {
	threadID, _, _ := appServerGatewayServerRequestScope(frame.Params)
	requestID := gatewayRequestIDKey(frame.ID)
	if threadID == "" || requestID == "" {
		return nil, nil
	}
	attempt := &brokerStartingTurn{threadID: threadID, method: method}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: "broker 已关闭"}
	}
	if b.startingTurns[requestID] != nil {
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: "回合请求仍等待上游回执"}
	}
	if b.startingTurns == nil {
		b.startingTurns = make(map[string]*brokerStartingTurn)
	}
	b.startingTurns[requestID] = attempt
	return func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		if b.startingTurns[requestID] == attempt {
			delete(b.startingTurns, requestID)
		}
	}, nil
}

func (b *codexGatewayBroker) observeTurnResponse(messageType int, payload []byte) bool {
	if messageType != websocket.TextMessage {
		return false
	}
	b.mu.Lock()
	inFlight := len(b.startingTurns) != 0 && !b.closed
	b.mu.Unlock()
	if !inFlight {
		return false
	}
	var frame appServerGatewayFrame
	if json.Unmarshal(payload, &frame) != nil || frame.ID == nil || strings.TrimSpace(frame.Method) != "" ||
		(len(frame.Result) == 0 && len(frame.Error) == 0) {
		return false
	}
	requestID := gatewayRequestIDKey(frame.ID)
	b.mu.Lock()
	defer b.mu.Unlock()
	attempt := b.startingTurns[requestID]
	if b.closed || attempt == nil {
		return false
	}
	delete(b.startingTurns, requestID)
	if len(frame.Error) > 0 {
		return true
	}
	type turnSnapshot struct {
		ID     string `json:"id"`
		Status string `json:"status"`
	}
	var result struct {
		Turn   turnSnapshot `json:"turn"`
		Thread struct {
			ID     string `json:"id"`
			Status struct {
				Type string `json:"type"`
			} `json:"status"`
			Turns []turnSnapshot `json:"turns"`
		} `json:"thread"`
	}
	if json.Unmarshal(frame.Result, &result) != nil {
		return true
	}
	switch attempt.method {
	case "turn/start", "thread/queue/start":
		if result.Turn.Status == "inProgress" {
			if _, ended := attempt.ended[result.Turn.ID]; ended {
				break
			}
			turnID := result.Turn.ID
			if attempt.overflow {
				// 终态证据超出窗口时只保留线程，不再用回执重建具体回合。
				turnID = ""
			}
			b.activateTurnLocked(attempt.threadID, turnID)
		}
	case "thread/resume":
		if result.Thread.ID == attempt.threadID && result.Thread.Status.Type == "active" && !attempt.observed {
			turnID := ""
			for _, turn := range result.Thread.Turns {
				if turn.Status == "inProgress" && turn.ID != "" {
					turnID = turn.ID
				}
			}
			b.activateTurnLocked(attempt.threadID, turnID)
		}
	}
	return true
}

func (b *codexGatewayBroker) observeTurnEventLocked(threadID, turnID string, ended bool) {
	for _, attempt := range b.startingTurns {
		if threadID != "" && attempt.threadID != threadID {
			continue
		}
		attempt.observed = true
		if !ended || turnID == "" || (attempt.method != "turn/start" && attempt.method != "thread/queue/start") {
			continue
		}
		if _, seen := attempt.ended[turnID]; seen {
			continue
		}
		if len(attempt.ended) >= brokerStartingTurnEvidenceLimit {
			attempt.overflow = true
			continue
		}
		if attempt.ended == nil {
			attempt.ended = make(map[string]struct{})
		}
		attempt.ended[turnID] = struct{}{}
	}
}

func (b *codexGatewayBroker) activateTurnLocked(threadID, turnID string) {
	if turnID == "" && b.threadHasActiveTurnLocked(threadID) {
		return
	}
	if b.activeTurns == nil {
		b.activeTurns = make(map[brokerTurnKey]struct{})
	}
	delete(b.activeTurns, brokerTurnKey{threadID: threadID})
	b.activeTurns[brokerTurnKey{threadID: threadID, turnID: turnID}] = struct{}{}
}

func (b *codexGatewayBroker) retireActiveTurnsLocked(threadID, turnID string) {
	if threadID == "" {
		clear(b.activeTurns)
	} else if turnID == "" {
		for key := range b.activeTurns {
			if key.threadID == threadID {
				delete(b.activeTurns, key)
			}
		}
	} else {
		delete(b.activeTurns, brokerTurnKey{threadID: threadID, turnID: turnID})
		delete(b.activeTurns, brokerTurnKey{threadID: threadID})
	}
}

func (b *codexGatewayBroker) threadHasActiveTurnLocked(threadID string) bool {
	for key := range b.activeTurns {
		if key.threadID == threadID {
			return true
		}
	}
	return false
}
