package httpapi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
)

// Read receipts belong to a durable thread. A missing map is distinct from an
// eligible page with no entries and from a receipt whose firstUnread is null.
type codexReadState struct {
	Revision    string `json:"revision"`
	FirstUnread *struct {
		Type   string `json:"type"`
		TurnID string `json:"turnId,omitempty"`
	} `json:"firstUnread"`
}

func validReceiptField(s string) bool {
	return len(s) > 0 && len(s) <= 1024 && s == strings.TrimSpace(s) && !strings.ContainsAny(s, "\x00\r\n")
}

func (s codexReadState) valid() bool {
	if !validReceiptField(s.Revision) {
		return false
	}
	first := s.FirstUnread
	return first == nil || (first.Type == "threadStart" && first.TurnID == "") ||
		(first.Type == "turn" && validReceiptField(first.TurnID))
}

func pageReadStates(runtime string, raw json.RawMessage, rows []committedThreadListRow) json.RawMessage {
	if runtime != appServerRuntimeCodexID || len(raw) == 0 {
		return nil
	}
	var input map[string]json.RawMessage
	if json.Unmarshal(raw, &input) != nil || input == nil {
		return json.RawMessage("null")
	}
	out := make(map[string]codexReadState, len(rows))
	for _, row := range rows {
		id := row.candidate.threadID
		var actual string
		var state codexReadState
		if json.Unmarshal(row.candidate.itemFields["id"], &actual) == nil && actual == id && validReceiptField(id) &&
			json.Unmarshal(input[id], &state) == nil && state.valid() {
			out[id] = state
		}
	}
	result, _ := json.Marshal(out)
	return result
}

// A reconnect cache hit alone does not grant access. Recheck the current
// connection and workspace after resolving restriction floors.
func (p *appServerGatewayPolicy) currentStateThread(id string, gen uint64, write bool) bool {
	if p.runtimeID != appServerRuntimeCodexID || !validReceiptField(id) || p.router == nil || p.router.projects == nil {
		return false
	}
	allowed, ok := p.allowedThread(id)
	if !ok || allowed.pushSeededOnly || allowed.cwdMissing || allowed.scopeID == "" || (write && gatewayThreadRejectsWrites(allowed)) {
		return false
	}
	scope, ok := p.router.gatewayScopeForPath(allowed.cwd)
	if !ok || scope.id != allowed.scopeID {
		return false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	current, ok := p.allowedThreads[id]
	return ok && !p.closed && (p.currentSinkGen == nil || (gen != 0 && p.activeSinkGen() == gen)) &&
		current.cwd == allowed.cwd && current.scopeID == scope.id && !current.pushSeededOnly && !current.cwdMissing &&
		(!write || !gatewayThreadRejectsWrites(current))
}

func (p *appServerGatewayPolicy) allowReadStateNotification(raw json.RawMessage) bool {
	var params struct {
		ThreadID string         `json:"threadId"`
		State    codexReadState `json:"readState"`
	}
	return json.Unmarshal(raw, &params) == nil && params.State.valid() && p.currentStateThread(params.ThreadID, p.activeSinkGen(), false)
}

func (p *appServerGatewayPolicy) validateReadStateEdit(params map[string]any, gen uint64) error {
	id, _ := params["threadId"].(string)
	revision, _ := params["expectedRevision"].(string)
	operation, _ := params["operation"].(map[string]any)
	if len(params) != 3 || len(operation) != 1 || (operation["type"] != "read" && operation["type"] != "unread") || !validReceiptField(revision) {
		return fmt.Errorf("thread/readState/update 需要明确的阅读操作和所见版本")
	}
	if !p.currentStateThread(id, gen, true) {
		return fmt.Errorf("当前连接未获得修改此会话阅读标记的权限")
	}
	return nil
}

// Read-state refreshes never continue an ordinary list cursor. An older
// server can silently ignore includedThreadIds, so check the result before
// normal list processing can discover any other rows.
func (p *appServerGatewayPolicy) readStateBatchIDs(params map[string]any, gen uint64) map[string]struct{} {
	raw, _ := params["includedThreadIds"].([]any)
	limit, _ := gatewayJSONNumberInt64(params["limit"])
	if len(params) != 4 || params["mimiAppServerOnly"] != true || params["useStateDbOnly"] != true ||
		len(raw) == 0 || len(raw) > 20 || limit != int64(len(raw)) {
		return nil
	}
	ids := make(map[string]struct{}, len(raw))
	for _, entry := range raw {
		id, _ := entry.(string)
		if _, duplicate := ids[id]; duplicate || !p.currentStateThread(id, gen, false) {
			return nil
		}
		ids[id] = struct{}{}
	}
	return ids
}

func (p *appServerGatewayPolicy) matchesReadStateBatch(rows []json.RawMessage, ids map[string]struct{}, gen uint64) bool {
	if len(rows) > len(ids) {
		return false
	}
	seen := make(map[string]bool, len(rows))
	for _, raw := range rows {
		var row struct {
			ID string `json:"id"`
		}
		if json.Unmarshal(raw, &row) != nil {
			return false
		}
		if _, ok := ids[row.ID]; !ok || seen[row.ID] || !p.currentStateThread(row.ID, gen, false) {
			return false
		}
		seen[row.ID] = true
	}
	return true
}

func (p *appServerGatewayPolicy) validDesktopProbe(params map[string]any, gen uint64) bool {
	id, _ := params["threadId"].(string)
	limit, _ := gatewayJSONNumberInt64(params["limit"])
	return len(params) == 5 && params["mimiStatusProbe"] == true && limit == 1 &&
		params["itemsView"] == "notLoaded" && params["sortDirection"] == "desc" &&
		p.currentStateThread(id, gen, false)
}

// A status probe never activates a transcript watcher or grants access to
// related threads. Only expose the latest turn boundary and current lock hint.
func (p *appServerGatewayPolicy) desktopProbeResponse(frame appServerGatewayFrame, pending appServerGatewayPendingThreadRequest) ([]byte, bool, *appServerGatewayPolicyError) {
	id := pending.threadID
	if !p.currentStateThread(id, pending.clientSinkGen, false) {
		return nil, false, &appServerGatewayPolicyError{id: frame.ID, target: "client", message: "会话状态查询已失效"}
	}
	result := map[string]any{"data": []any{}}
	snapshot := p.probeWriterHolders([]string{id}, false)
	if snapshot.known {
		_, held := snapshot.held[id]
		result["writerHeldElsewhere"] = held
	}
	var page struct {
		Data []struct {
			ID          string          `json:"id"`
			Status      string          `json:"status"`
			StartedAt   *int64          `json:"startedAt"`
			CompletedAt json.RawMessage `json:"completedAt"`
		} `json:"data"`
	}
	if json.Unmarshal(frame.Result, &page) == nil && len(page.Data) == 1 {
		t := page.Data[0]
		var end int64
		// A missing start is unknown. Zero would turn a valid completion into a rejected release on iOS.
		validStart := t.StartedAt == nil || *t.StartedAt > 0
		validEnd := json.Unmarshal(t.CompletedAt, &end) == nil && end > 0 && (t.StartedAt == nil || end >= *t.StartedAt)
		open := bytes.Equal(bytes.TrimSpace(t.CompletedAt), []byte("null"))
		if validStart && validReceiptField(t.ID) && ((open && (t.Status == "interrupted" || t.Status == "inProgress")) ||
			(validEnd && (t.Status == "completed" || t.Status == "failed" || t.Status == "interrupted"))) {
			result["data"] = []any{map[string]any{"id": t.ID, "status": t.Status, "startedAt": t.StartedAt, "completedAt": t.CompletedAt}}
		}
	}
	out, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": frame.ID, "result": result})
	if err != nil {
		return nil, false, &appServerGatewayPolicyError{id: frame.ID, target: "client", message: "会话状态不可用"}
	}
	return out, true, nil
}
