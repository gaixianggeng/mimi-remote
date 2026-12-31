package httpapi

import (
	"encoding/json"
	"slices"
	"strings"
)

// Only decode protocol item slots. Tool arguments, results and message content
// can contain arbitrary objects resembling subagent records.
type appServerGatewayTurnWire struct {
	Items []appServerGatewayRelationItem `json:"items"`
}

type appServerGatewayRelationItem struct {
	SenderThreadID    json.RawMessage `json:"senderThreadId"`
	Type              string          `json:"type"`
	Tool              json.RawMessage `json:"tool"`
	Kind              json.RawMessage `json:"kind"`
	ReceiverThreadIDs []string        `json:"receiverThreadIds"`
	AgentThreadID     string          `json:"agentThreadId"`
	AgentPath         string          `json:"agentPath"`
}

// Legacy items omitted the discriminator. An explicit null, invalid value or
// unknown operation must not fall back to that legacy shape.
func matchesSubagentOperation(raw json.RawMessage, operations ...string) bool {
	if len(raw) == 0 {
		return true
	}
	var value string
	return json.Unmarshal(raw, &value) == nil && slices.Contains(operations, value)
}

func (item appServerGatewayRelationItem) appendReceivers(ids []string, parentID string) []string {
	// A worker may contact its parent or a peer. Treating the recipient as
	// its child would make that thread read-only across every connection.
	switch item.Type {
	case "collabAgentToolCall":
		if !matchesSubagentOperation(item.Tool, "spawnAgent", "spawn_agent") {
			return ids
		}
		if len(item.SenderThreadID) > 0 {
			var sender string
			if json.Unmarshal(item.SenderThreadID, &sender) != nil || sender == "" || sender != parentID {
				return ids
			}
		}
		return append(ids, item.ReceiverThreadIDs...)
	case "subAgentActivity":
		if item.AgentPath == "/root" || !matchesSubagentOperation(item.Kind, "started", "completed", "interrupted") {
			return ids
		}
		return append(ids, item.AgentThreadID)
	}
	return ids
}

func receiverThreadIDsFromWireTurns(turns []appServerGatewayTurnWire, parentID string) []string {
	var ids []string
	for _, turn := range turns {
		for _, item := range turn.Items {
			ids = item.appendReceivers(ids, parentID)
		}
	}
	return ids
}

func receiverThreadIDsFromJSON(raw json.RawMessage, parentID string) []string {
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
	ids := receiverThreadIDsFromWireTurns(result.Thread.Turns, parentID)
	ids = append(ids, receiverThreadIDsFromWireTurns(result.Turns, parentID)...)
	return append(ids, receiverThreadIDsFromWireTurns(result.Data, parentID)...)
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
		parentID, ids = params.ThreadID, params.Item.appendReceivers(nil, params.ThreadID)
	case "turn/started", "turn/completed":
		var params struct {
			ThreadID string                   `json:"threadId"`
			Turn     appServerGatewayTurnWire `json:"turn"`
		}
		if json.Unmarshal(raw, &params) != nil {
			return
		}
		parentID, ids = params.ThreadID, receiverThreadIDsFromWireTurns([]appServerGatewayTurnWire{params.Turn}, params.ThreadID)
	case "thread/started":
		var params struct {
			Thread appServerGatewayThreadWire `json:"thread"`
		}
		if json.Unmarshal(raw, &params) != nil {
			return
		}
		parentID, ids = params.Thread.ID, receiverThreadIDsFromWireTurns(params.Thread.Turns, params.Thread.ID)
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
	// Claude receiver IDs are adapter-local tool invocation handles.
	// Reading a Claude thread always requires its own authorization.
	if normalizeAppServerRuntimeID(runtimeID) == appServerRuntimeClaudeID {
		return nil
	}
	seen := map[string]struct{}{}
	out := make([]appServerGatewayAllowedThread, 0, len(ids))
	for _, rawID := range ids {
		id := strings.TrimSpace(rawID)
		if id == "" || id != rawID || id == parentID || strings.HasPrefix(id, "swarm-pending:") {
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
func receiverThreadIDsFromItemEntries(raw json.RawMessage, turnID, parentID string) []string {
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
		ids = entry.Item.appendReceivers(ids, parentID)
	}
	return ids
}
