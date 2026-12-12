package httpapi

import (
	"encoding/json"
	"strings"
)

// Only decode protocol item slots. Tool arguments, results and message content
// can contain arbitrary objects resembling subagent records.
type appServerGatewayTurnWire struct {
	Items []appServerGatewayRelationItem `json:"items"`
}

type appServerGatewayRelationItem struct {
	Type              string   `json:"type"`
	ReceiverThreadIDs []string `json:"receiverThreadIds"`
	AgentThreadID     string   `json:"agentThreadId"`
}

func (item appServerGatewayRelationItem) appendReceivers(ids []string) []string {
	switch item.Type {
	case "collabAgentToolCall":
		return append(ids, item.ReceiverThreadIDs...)
	case "subAgentActivity":
		return append(ids, item.AgentThreadID)
	}
	return ids
}

func receiverThreadIDsFromWireTurns(turns []appServerGatewayTurnWire) []string {
	var ids []string
	for _, turn := range turns {
		for _, item := range turn.Items {
			ids = item.appendReceivers(ids)
		}
	}
	return ids
}

func receiverThreadIDsFromJSON(raw json.RawMessage) []string {
	var result struct {
		Thread struct {
			Turns []appServerGatewayTurnWire `json:"turns"`
		} `json:"thread"`
		Turns []appServerGatewayTurnWire `json:"turns"`
		Data  []appServerGatewayTurnWire `json:"data"`
	}
	if json.Unmarshal(raw, &result) != nil {
		return nil
	}
	ids := receiverThreadIDsFromWireTurns(result.Thread.Turns)
	ids = append(ids, receiverThreadIDsFromWireTurns(result.Turns)...)
	return append(ids, receiverThreadIDsFromWireTurns(result.Data)...)
}

func (p *appServerGatewayPolicy) allowRelatedThreadsFromNotification(method string, raw json.RawMessage) {
	var parentID string
	var ids []string
	switch method {
	case "item/started", "item/completed":
		var params struct {
			ThreadID string                       `json:"threadId"`
			Item     appServerGatewayRelationItem `json:"item"`
		}
		if json.Unmarshal(raw, &params) != nil {
			return
		}
		parentID, ids = params.ThreadID, params.Item.appendReceivers(nil)
	case "turn/started", "turn/completed":
		var params struct {
			ThreadID string                   `json:"threadId"`
			Turn     appServerGatewayTurnWire `json:"turn"`
		}
		if json.Unmarshal(raw, &params) != nil {
			return
		}
		parentID, ids = params.ThreadID, receiverThreadIDsFromWireTurns([]appServerGatewayTurnWire{params.Turn})
	case "thread/started":
		var params struct {
			Thread appServerGatewayThreadWire `json:"thread"`
		}
		if json.Unmarshal(raw, &params) != nil {
			return
		}
		parentID, ids = params.Thread.ID, receiverThreadIDsFromWireTurns(params.Thread.Turns)
	default:
		return
	}
	if len(ids) == 0 || parentID == "" || parentID != strings.TrimSpace(parentID) {
		return
	}
	parent, ok := p.allowedThread(parentID)
	if !ok {
		return
	}
	for _, related := range relatedThreadsForParent(ids, parentID, normalizeAppServerRuntimeID(p.runtimeID), parent.cwd, parent.scopeID) {
		p.allowThread(related)
	}
}

func relatedThreadsForParent(ids []string, parentID string, runtimeID string, cwd string, scopeID string) []appServerGatewayAllowedThread {
	seen := map[string]struct{}{}
	out := make([]appServerGatewayAllowedThread, 0, len(ids))
	for _, rawID := range ids {
		id := strings.TrimSpace(rawID)
		if id == "" || id != rawID || id == parentID {
			continue
		}
		if _, exists := seen[id]; exists {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, appServerGatewayAllowedThread{
			id:                   id,
			runtimeID:            runtimeID,
			cwd:                  cwd,
			scopeID:              scopeID,
			canAcceptDirectInput: false,
			directInputKnown:     true,
			// MIM-24 Phase 1 只允许从父会话查看子 Thread。即使后续
			// thread/read 返回 true，也不能把父侧派生出的权限升级成可写。
			readOnly:         true,
			readOnlySubagent: true,
		})
	}
	return out
}

// Each entry belongs to the turn requested on the authorized parent. A
// malformed page cannot introduce even partially valid child permissions.
func receiverThreadIDsFromItemEntries(raw json.RawMessage, turnID string) []string {
	var page struct {
		Data []struct {
			TurnID string
			Item   struct {
				ID string
				appServerGatewayRelationItem
			}
		}
	}
	if json.Unmarshal(raw, &page) != nil {
		return nil
	}
	var ids []string
	for _, entry := range page.Data {
		if strings.TrimSpace(entry.TurnID) == "" || (turnID != "" && entry.TurnID != turnID) || strings.TrimSpace(entry.Item.ID) == "" {
			return nil
		}
		ids = entry.Item.appendReceivers(ids)
	}
	return ids
}
