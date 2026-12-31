package httpapi

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"path/filepath"
	"strings"
	"time"

	"github.com/gorilla/websocket"
)

type htmlBlock struct {
	BlockID      string `json:"blockId"`
	ArtifactID   string `json:"artifactId"`
	ThreadID     string `json:"threadId"`
	TurnID       string `json:"turnId"`
	ItemID       string `json:"itemId"`
	Anchor       int    `json:"anchor"`
	Kind         string `json:"kind"`
	RelativePath string `json:"relativePath,omitempty"`
}

// Called after filtering and sink selection, before writing a real downstream frame.
// No directory probes, reads, or upstream requests on the websocket writer path.
func (p *appServerGatewayPolicy) prepareHTMLDelivery(
	conn *websocket.Conn, gen uint64, payload []byte, history *appServerGatewayPendingHistoryRequest,
) ([]byte, func(bool)) {
	if p == nil || p.router == nil || conn == nil || p.router.artifacts.boundCount.Load() == 0 {
		return payload, nil
	}
	r := p.router
	r.artifacts.mu.Lock()
	client := r.artifacts.clients[conn]
	allowHTML := client != nil && client.allowHTML
	allowA2UI := client != nil && client.allowA2UI
	r.artifacts.mu.Unlock()
	if !allowHTML && !allowA2UI {
		return payload, nil
	}

	mayHTML := allowHTML && p.runtimeID == appServerRuntimeCodexID &&
		(bytes.Contains(payload, []byte("visualize")) || bytes.Contains(payload, []byte("mimi-visualization")))
	mayA2UI := allowA2UI && a2uiRuntimeLocal(r.cfg, p.runtimeID) && containsA2UISuffixFold(payload)
	mayForged := bytes.Contains(payload, []byte("mimiPresentation"))
	if !mayHTML && !mayA2UI && !mayForged {
		return payload, nil
	}

	var frame map[string]any
	decoder := json.NewDecoder(bytes.NewReader(payload))
	decoder.UseNumber()
	if decoder.Decode(&frame) != nil || frame == nil {
		return payload, nil
	}
	_, forged := frame["mimiPresentation"]
	delete(frame, "mimiPresentation")
	_, hasRequestID := frame["id"]
	isHistory := history != nil && history.artifactSinkGen == gen
	isLiveItem := !isHistory && frame["method"] == "item/completed" && !hasRequestID
	var threadID string
	if isHistory {
		threadID = history.threadID
	} else if isLiveItem {
		params, _ := frame["params"].(map[string]any)
		threadID, _ = params["threadId"].(string)
	}
	thread, ok := p.allowedThread(threadID)
	commonAuthorized := ok && !thread.pushSeededOnly && !thread.cwdMissing && thread.id == threadID &&
		thread.runtimeID == p.runtimeID && thread.cwd != "" && thread.scopeID != "" &&
		!p.isClosed() && p.activeSinkGen() == gen
	home, local := htmlLocalHome(r.cfg)
	htmlAuthorized := mayHTML && r.capabilities.enabled(htmlArtifactCapability) && local &&
		commonAuthorized && thread.runtimeID == appServerRuntimeCodexID
	a2uiAuthorized := mayA2UI && r.capabilities.enabled(a2uiArtifactCapability) &&
		a2uiRuntimeLocal(r.cfg, p.runtimeID) && commonAuthorized && filepath.IsAbs(thread.cwd)
	configuredRoot := ""
	if a2uiAuthorized {
		configuredRoot = r.configuredWorkspaceAliasForThread(thread.scopeID, thread.cwd)
	}

	var grants []*htmlGrant
	var projected []map[string]any
	changed := forged
	visit := func(turnID, turnStatus string, isItemsList bool, parentItemID string, item map[string]any) {
		if item["type"] != "agentMessage" {
			return
		}
		content, _ := item["text"].(string)
		itemID, _ := item["id"].(string)
		if mayHTML && (strings.Contains(content, "visualize") || strings.Contains(content, "mimi-visualization")) &&
			(turnStatus == "" || turnStatus == "completed") {
			accept := htmlAuthorized && turnID != "" && itemID != "" && len(turnID) <= 256 && len(itemID) <= 256 &&
				item["phase"] != "commentary"
			before := len(grants)
			var contentHash [32]byte
			var contentHashed bool
			updated := rewriteHTMLMarkers(content, func(path string, ordinal int) string {
				if !accept || len(grants) >= 32 || ordinal >= 12 {
					return ""
				}
				var forkProof *htmlForkGrantProof
				if !validVisualizationPath(home, threadID, path) {
					if history == nil || history.forkHTML == nil || item["phase"] != "final_answer" {
						return ""
					}
					proof, ok := history.forkHTML[htmlForkMarkerKey{turnID: turnID, itemID: itemID, path: path, anchor: ordinal}]
					if !ok || proof.parentThreadID == "" || proof.parentThreadID == threadID {
						return ""
					}
					if !contentHashed {
						contentHash = sha256.Sum256([]byte(content))
						contentHashed = true
					}
					if proof.contentHash != contentHash || proof.contentLen != len(content) {
						return ""
					}
					forkProof = &proof
				}
				anchor, _ := json.Marshal([]any{threadID, turnID, itemID, ordinal, path})
				digest := sha256.Sum256(anchor)
				var opaque [16]byte
				if _, err := rand.Read(opaque[:]); err != nil {
					return ""
				}
				descriptor := htmlBlock{
					BlockID: hex.EncodeToString(digest[:16]), ArtifactID: hex.EncodeToString(opaque[:]),
					ThreadID: threadID, TurnID: turnID, ItemID: itemID, Anchor: ordinal, Kind: htmlArtifactKind,
				}
				grants = append(grants, &htmlGrant{
					policy: p, sinkGen: gen, owner: thread, path: path, forkProof: forkProof,
					descriptor: descriptor, delivered: make(chan struct{}), expires: time.Now().Add(htmlGrantTTL),
				})
				return descriptor.BlockID
			})
			if content != updated {
				item["text"] = updated
				changed = true
			}
			if len(grants) > before {
				projected = append(projected, item)
			}
		}
		if a2uiAuthorized && containsA2UISuffixFold([]byte(content)) {
			itemParent, _ := item["parentItemId"].(string)
			turnEligible := false
			switch {
			case isHistory && !isItemsList:
				turnEligible = parentItemID == "" && itemParent == "" && turnStatus == "completed"
			case isItemsList:
				turnEligible = parentItemID == "" && itemParent == "" &&
					(turnStatus == "completed" || (turnStatus == "" && p.isHistoryTurnCompletedForA2UI(threadID, turnID)))
			case isLiveItem:
				turnEligible = parentItemID == "" && itemParent == "" &&
					(turnStatus == "" || turnStatus == "completed") &&
					!p.isTerminalFailureTurnForA2UI(threadID, turnID)
			}
			if turnEligible && turnID != "" && itemID != "" && len(turnID) <= 256 && len(itemID) <= 256 &&
				a2uiAssistantPhaseAllowed(item) && a2uiItemStatusAllowed(item) {
				before := len(grants)
				grants = p.appendA2UIGrants(grants, gen, thread, configuredRoot, turnID, itemID, content)
				if len(grants) > before {
					changed = true
				}
			}
		}
	}
	if isHistory {
		result, _ := frame["result"].(map[string]any)
		visitArtifactHistory(result, *history, visit)
	} else if isLiveItem && threadID != "" {
		params, _ := frame["params"].(map[string]any)
		item, _ := params["item"].(map[string]any)
		turn, _ := params["turnId"].(string)
		turnStatus, _ := params["turnStatus"].(string)
		if turnStatus == "" {
			turnStatus, _ = params["status"].(string)
		}
		parentItemID, _ := params["parentItemId"].(string)
		visit(turn, strings.TrimSpace(turnStatus), false, strings.TrimSpace(parentItemID), item)
	}
	if !changed {
		return payload, nil
	}
	if len(grants) > 0 {
		blocks := make([]htmlBlock, 0, len(grants))
		for _, g := range grants {
			blocks = append(blocks, g.descriptor)
		}
		// Keep transient grants outside the projected message body and out of history caches.
		frame["mimiPresentation"] = map[string]any{"blocks": blocks}
	}
	updated, err := json.Marshal(frame)
	withinCap := len(updated) <= appServerGatewayHistoryResponseCapBytes || (history != nil && history.redactOnly)
	if err == nil && withinCap {
		if len(grants) == 0 {
			return updated, nil
		}
		if finish := r.artifacts.reserve(conn, grants); finish != nil {
			return updated, finish
		}
	}
	// A failed reservation or an oversized projection must never restore upstream
	// paths or descriptors. Keep the prose and replace unbacked cards with text.
	delete(frame, "mimiPresentation")
	for _, item := range projected {
		content, _ := item["text"].(string)
		item["text"] = rewriteHTMLMarkers(content, nil)
	}
	// This is a JSON WebSocket frame. Avoid expanding ordinary <, > and & text
	// past the history limit during the fallback round trip.
	var fallback bytes.Buffer
	encoder := json.NewEncoder(&fallback)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(frame); err == nil {
		data := bytes.TrimSuffix(fallback.Bytes(), []byte{'\n'})
		if history == nil || history.redactOnly || len(data) <= appServerGatewayHistoryResponseCapBytes {
			return data, nil
		}
	}
	if history != nil {
		id, _ := json.Marshal(frame["id"])
		raw := json.RawMessage(id)
		data, _ := gatewayPolicyErrorPayload(p.historyResponseTooLargeError(&raw, *history, fallback.Len()))
		return data, nil
	}
	return []byte("{}"), nil
}

func visitHTMLHistory(
	result map[string]any,
	request appServerGatewayPendingHistoryRequest,
	visit func(turnID string, item map[string]any),
) {
	visitArtifactHistory(result, request, func(turnID, turnStatus string, _ bool, _ string, item map[string]any) {
		if turnStatus != "" && turnStatus != "completed" {
			return
		}
		visit(turnID, item)
	})
}

func visitArtifactHistory(
	result map[string]any,
	request appServerGatewayPendingHistoryRequest,
	visit func(turnID, turnStatus string, isItemsList bool, parentItemID string, item map[string]any),
) {
	data, _ := result["data"].([]any)
	switch request.method {
	case "thread/items/list":
		for _, value := range data {
			entry, _ := value.(map[string]any)
			turn, _ := entry["turnId"].(string)
			if turn == "" || turn != request.filterFingerprint {
				continue
			}
			turnStatus, _ := entry["turnStatus"].(string)
			parentItemID, _ := entry["parentItemId"].(string)
			item, _ := entry["item"].(map[string]any)
			visit(turn, strings.TrimSpace(turnStatus), true, strings.TrimSpace(parentItemID), item)
		}
		return
	case "thread/resume", "thread/read":
		thread, _ := result["thread"].(map[string]any)
		if thread["id"] != request.threadID {
			return
		}
		data, _ = thread["turns"].([]any)
	case "thread/turns/list":
	default:
		return
	}
	for _, value := range data {
		turn, _ := value.(map[string]any)
		status, _ := turn["status"].(string)
		status = strings.TrimSpace(status)
		turnID, _ := turn["id"].(string)
		items, _ := turn["items"].([]any)
		for _, value := range items {
			item, _ := value.(map[string]any)
			visit(turnID, status, false, "", item)
		}
	}
}

const (
	visualizePrefix = "\ue200visualize\ue202"
	visualizeSuffix = "\ue201"
)

// The existing detector also recognizes paths in JSON strings. A visualization under
// a temporary CODEX_HOME must never become an ordinary temporary file grant, including
// on clients without artifact support and when an item is only partially delivered.
func withoutVisualizationReferences(text string) string {
	if !strings.Contains(text, visualizePrefix) {
		return text
	}
	var visible strings.Builder
	for {
		before, rest, found := strings.Cut(text, visualizePrefix)
		visible.WriteString(before)
		if !found {
			return visible.String()
		}
		visible.WriteByte(' ')
		end := strings.IndexAny(rest, visualizeSuffix+"\n")
		if end == -1 {
			return visible.String()
		}
		if rest[end] == '\n' {
			text = rest[end:]
		} else {
			text = rest[end+len(visualizeSuffix):]
		}
	}
}

// Only standalone directives are eligible. Fenced examples, indented code, quotes, prose
// and incomplete directives do not grant access. Keep ordinal identity for repeated paths.
func rewriteHTMLMarkers(content string, block func(string, int) string) string {
	lines := strings.Split(content, "\n")
	fence := ""
	ordinal := 0
	for index, line := range lines {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "```") || strings.HasPrefix(trimmed, "~~~") {
			marker := trimmed[:1]
			length := len(trimmed) - len(strings.TrimLeft(trimmed, marker))
			if fence == "" {
				fence = trimmed[:length]
			} else if strings.HasPrefix(trimmed, fence) && length == len(trimmed) {
				fence = ""
			}
			continue
		}
		if fence != "" || strings.HasPrefix(line, "    ") || strings.HasPrefix(line, "\t") {
			continue
		}
		if strings.HasPrefix(trimmed, "<mimi-visualization ") {
			lines[index] = "[HTML]"
			continue
		}
		if !strings.HasPrefix(trimmed, visualizePrefix) || !strings.HasSuffix(trimmed, visualizeSuffix) {
			continue
		}
		raw := strings.TrimSuffix(strings.TrimPrefix(trimmed, visualizePrefix), visualizeSuffix)
		if strings.Contains(raw, visualizeSuffix) {
			continue
		}
		lines[index] = "[HTML]"
		if block == nil {
			continue
		}
		path, valid := visualizationMarkerPath(raw)
		if !valid {
			continue
		}
		id := block(path, ordinal)
		ordinal++
		if id != "" {
			lines[index] = "\n<mimi-visualization id=\"" + id + "\"></mimi-visualization>\n"
		}
	}
	return strings.Join(lines, "\n")
}

func visualizationMarkerPath(raw string) (string, bool) {
	if len(raw) > 8192 {
		return "", false
	}
	// This shape has exactly one field. A map would silently accept duplicate keys.
	d := json.NewDecoder(strings.NewReader(raw))
	start, err := d.Token()
	if err != nil || start != json.Delim('{') {
		return "", false
	}
	key, err := d.Token()
	var path string
	if err != nil || key != "path" || d.Decode(&path) != nil || path == "" || d.More() {
		return "", false
	}
	end, err := d.Token()
	return path, err == nil && end == json.Delim('}') && d.Decode(new(any)) == io.EOF
}
