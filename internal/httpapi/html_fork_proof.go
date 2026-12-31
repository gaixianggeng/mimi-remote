package httpapi

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"slices"
	"strings"
)

type htmlForkPageProof map[htmlForkMarkerKey]htmlForkGrantProof

// 在最终获准转发的历史响应上按页核实继承来源。这里允许只读打开 rollout，
// 但只把当页候选的核对结果挂在本次响应的临时登记上；写 socket 时不碰文件。
func (p *appServerGatewayPolicy) prepareForkHTMLProof(payload []byte, history *appServerGatewayPendingHistoryRequest) {
	if history == nil {
		return
	}
	history.forkHTML = nil
	if p == nil || p.runtimeID != appServerRuntimeCodexID || p.router == nil || p.isClosed() ||
		history.artifactSinkGen != p.activeSinkGen() || history.threadID == "" ||
		!bytes.Contains(payload, []byte("visualize")) ||
		!p.router.capabilities.enabled(htmlArtifactCapability) {
		return
	}
	home, local := htmlLocalHome(p.router.cfg)
	if !local {
		return
	}
	thread, ok := p.allowedThread(history.threadID)
	if !ok || thread.id != history.threadID || thread.runtimeID != appServerRuntimeCodexID ||
		thread.pushSeededOnly || thread.cwdMissing || thread.cwd == "" || thread.scopeID == "" {
		return
	}
	var frame map[string]any
	decoder := json.NewDecoder(bytes.NewReader(payload))
	decoder.UseNumber()
	if decoder.Decode(&frame) != nil || frame == nil {
		return
	}
	result, _ := frame["result"].(map[string]any)
	candidates := make(map[htmlForkItemKey]*htmlForkCandidate)
	markerCount := 0
	overflow := false
	visitHTMLHistory(result, *history, func(turnID string, item map[string]any) {
		if overflow || item["type"] != "agentMessage" || item["phase"] != "final_answer" {
			return
		}
		content, _ := item["text"].(string)
		if !strings.Contains(content, "visualize") {
			return
		}
		itemID, _ := item["id"].(string)
		if !validForkIdentifier(turnID) || !validForkIdentifier(itemID) {
			return
		}
		key := htmlForkItemKey{turnID: turnID, itemID: itemID}
		contentHash := sha256.Sum256([]byte(content))
		rewriteHTMLMarkers(content, func(path string, ordinal int) string {
			if overflow || ordinal >= forkMaxMarkersPerItem {
				return ""
			}
			markerThread, ok := visualizationPathThreadID(home, path)
			if !ok || markerThread == history.threadID {
				return ""
			}
			candidate := candidates[key]
			if candidate == nil {
				if len(candidates) >= htmlForkPageMaxItems {
					overflow = true
					return ""
				}
				candidate = &htmlForkCandidate{contentHash: contentHash, contentLen: len(content)}
				candidates[key] = candidate
			} else if candidate.contentHash != contentHash || candidate.contentLen != len(content) {
				overflow = true
				return ""
			}
			marker := htmlForkCandidateMarker{path: path, anchor: ordinal, threadID: markerThread}
			if slices.Contains(candidate.markers, marker) {
				return ""
			}
			if markerCount >= htmlForkPageMaxMarkers {
				overflow = true
				return ""
			}
			candidate.markers = append(candidate.markers, marker)
			markerCount++
			return ""
		})
	})
	if overflow || len(candidates) == 0 {
		return
	}
	history.forkHTML = proveForkRolloutPage(home, history.threadID, thread.cwd, candidates)
}

// 只有取得并发读取名额后，才对本次读图重新打开两个会话记录。
func (r *Router) forkProofCurrent(g *htmlGrant) bool {
	if g.forkProof == nil {
		return true
	}
	home, ok := htmlLocalHome(r.cfg)
	return ok && verifyForkGrantProof(home, g.owner.id, g.owner.cwd, g.path, g.descriptor, g.forkProof)
}
