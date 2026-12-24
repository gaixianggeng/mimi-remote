package httpapi

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"strings"
)

const (
	historyPageChunkBytes = 512 << 10
	historyPageMaxBytes   = 64 << 20
)

type historyPageManifest struct {
	IDs       []string `json:"ids"`
	ByteCount int      `json:"byteCount"`
	SHA256    string   `json:"sha256"`
}

// 清单只由 gateway 生成。上游同名字段不能触发客户端自动读取输出缓存。
// 普通正文里出现字段名时检查它是否确实是结果顶层的键，包括 JSON 转义的写法。
func upstreamHistoryPageHasManifest(method string, result json.RawMessage) bool {
	if (method != "thread/turns/list" && method != "thread/items/list") ||
		(!bytes.Contains(result, []byte("mimiHistoryPage")) && !bytes.Contains(result, []byte("\\u"))) {
		return false
	}
	var page struct {
		Marker json.RawMessage `json:"mimiHistoryPage"`
	}
	return json.Unmarshal(result, &page) == nil && page.Marker != nil
}

// chunkSingleHistoryPage 只处理已缩到一条、图片和工具输出外置后仍超限的历史。
// 返回 false 时沿用原超限错误，不下发半页或无法读取的引用。
func (p *appServerGatewayPolicy) chunkSingleHistoryPage(payload []byte, frame appServerGatewayFrame, claim upstreamResponseClaim) (upstreamFrameDecision, bool) {
	request := claim.pendingHistory
	if (request.method != "thread/turns/list" && request.method != "thread/items/list") ||
		!claim.hasClientRequest || claim.clientRequest.expired || claim.clientRequest.method != request.method ||
		p.router == nil || p.router.historyOutput == nil {
		return upstreamFrameDecision{}, false
	}
	key := gatewayRequestIDKey(frame.ID)
	p.mu.Lock()
	pending, ok := p.pendingThreads[key]
	p.mu.Unlock()
	if !ok || !pending.historyPageChunks || pending.method != request.method || pending.threadID != request.threadID ||
		pending.itemsTurnID != request.filterFingerprint {
		return upstreamFrameDecision{}, false
	}
	thread, ok := p.allowedThread(request.threadID)
	if !ok || thread.id != request.threadID || thread.pushSeededOnly ||
		thread.scopeID == "" || thread.scopeID != pending.scopeID || thread.runtimeID != normalizeAppServerRuntimeID(p.runtimeID) {
		return upstreamFrameDecision{}, false
	}

	// frame.Result 是改写前的上游数据。只缓存本应下发的 result，不把原始大图重新装回去。
	var response struct {
		JSONRPC string          `json:"jsonrpc,omitempty"`
		Result  json.RawMessage `json:"result"`
	}
	if json.Unmarshal(payload, &response) != nil || len(response.Result) > historyPageMaxBytes ||
		!validSingleHistoryPage(response.Result, pending) {
		return upstreamFrameDecision{}, false
	}
	result := response.Result
	var parts []preparedBlobInput
	for start := 0; start < len(result); start += historyPageChunkBytes {
		end := min(start+historyPageChunkBytes, len(result))
		parts = append(parts, preparedBlobInput{contentType: "application/octet-stream", data: result[start:end]})
	}
	batch, ok := p.router.historyOutput.reservePreparedBatch(parts)
	if !ok {
		return upstreamFrameDecision{}, false
	}
	defer batch.cancel() // 与 commit 共用 once，提交成功后不再撤销。
	digest := sha256.Sum256(result)
	reply := map[string]any{
		"id": frame.ID,
		"result": map[string]historyPageManifest{
			"mimiHistoryPage": {IDs: batch.ids, ByteCount: len(result), SHA256: hex.EncodeToString(digest[:])},
		},
	}
	if response.JSONRPC != "" {
		reply["jsonrpc"] = response.JSONRPC
	}
	manifest, err := json.Marshal(reply)
	if err != nil || len(manifest) > appServerGatewayHistoryResponseCapBytes {
		return upstreamFrameDecision{}, false
	}
	// 上游处理和批量预留期间可能已换连接。只允许原登记代次完成并向原连接投递。
	if pending.clientSinkGen != p.activeSinkGen() || (p.currentSinkGen != nil && pending.clientSinkGen == 0) {
		p.completePendingThreadResponse(key, pending, nil)
		return upstreamFrameDecision{}, true
	}
	if !p.completePendingThreadResponse(key, pending, p.relatedThreadsFromResult(result, pending)) {
		return upstreamFrameDecision{}, true
	}
	release := batch.commit()
	// 清单代表客户端必须自动读回的整页，计入分块前的响应体量以保留跨页限流。
	p.recordHistoryResponseMetrics(request.method, len(manifest), false)
	p.recordHistoryResponseBudget(request, len(payload))
	p.rememberHistoryContinuation(request, result)
	p.router.observeAgentProducedFiles(payload)
	// 分块分支提前返回。与普通页一样，只从通过归属和连接代次校验的正文记录轮次状态。
	if p.enforcesInboundThreadAuthorization() {
		p.recordHistoryTurnOutcomes(payload, request)
	}
	return upstreamFrameDecision{
		forwardPayload: manifest, forward: true, targetSinkGen: pending.clientSinkGen, releasePins: release,
	}, true
}

func validSingleHistoryPage(result json.RawMessage, pending appServerGatewayPendingThreadRequest) bool {
	var page struct {
		ThreadID string `json:"threadId"`
		Data     []struct {
			ThreadID string `json:"threadId"`
			ID       string `json:"id"`
			TurnID   string `json:"turnId"`
			Item     struct {
				ID       string `json:"id"`
				ThreadID string `json:"threadId"`
			} `json:"item"`
		} `json:"data"`
	}
	if json.Unmarshal(result, &page) != nil || len(page.Data) != 1 ||
		(page.ThreadID != "" && page.ThreadID != pending.threadID) {
		return false
	}
	entry := page.Data[0]
	if entry.ThreadID != "" && entry.ThreadID != pending.threadID {
		return false
	}
	if pending.method == "thread/turns/list" {
		return strings.TrimSpace(entry.ID) != ""
	}
	return strings.TrimSpace(entry.Item.ID) != "" && entry.TurnID != "" &&
		(pending.itemsTurnID == "" || entry.TurnID == pending.itemsTurnID) &&
		(entry.Item.ThreadID == "" || entry.Item.ThreadID == pending.threadID)
}
