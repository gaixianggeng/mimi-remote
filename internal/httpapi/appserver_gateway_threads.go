package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/gorilla/websocket"
)

func (p *appServerGatewayPolicy) rememberPendingThreadResponseWithManagedUse(id *json.RawMessage, method string, cwd string, scopeID string, managedWorktreePath string) error {
	return p.rememberPendingThreadRequest(id, appServerGatewayPendingThreadRequest{
		method: method, cwd: cwd, scopeID: scopeID, managedWorktreePath: managedWorktreePath,
	})
}

func (p *appServerGatewayPolicy) rememberPendingThreadSearchResponse(id *json.RawMessage, limit int64, limitSet bool) error {
	return p.rememberPendingThreadRequest(id, appServerGatewayPendingThreadRequest{
		method: "thread/search", responseLimit: limit, responseLimitSet: limitSet,
	})
}

// appServerGatewayTrackingExhaustedReason 是登记占满后重置连接的关闭原因。
const appServerGatewayTrackingExhaustedReason = "gateway_pending_tracking_exhausted"

// errGatewayPendingTrackingExhausted 表示在途登记已满，且其中有超过等待时长仍未
// 回包的请求。登记不能删（旧响应可能随时到达），也不能一直占着让连接永久拒绝请求；
// 只有换一条上游连接才能确定旧响应不会再来，所以要求调用方重置连接。
var errGatewayPendingTrackingExhausted = errors.New("gateway 有请求超过等待时长仍未收到上游响应，在途登记已满，连接将重置，请重连")

func (p *appServerGatewayPolicy) rememberPendingThreadRequest(id *json.RawMessage, pending appServerGatewayPendingThreadRequest) error {
	key := gatewayRequestIDKey(id)
	if key == "" {
		if pending.managedWorktreePath != "" {
			return fmt.Errorf("gateway pending thread 请求缺少 id")
		}
		return nil
	}
	if p.beforePendingRemember != nil {
		p.beforePendingRemember()
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return fmt.Errorf("app-server gateway 连接已关闭")
	}
	if p.currentSinkGen != nil && pending.method == "thread/list" {
		activeGen := p.currentSinkGen()
		if pending.clientSinkGen == 0 || activeGen == 0 || pending.clientSinkGen != activeGen {
			return fmt.Errorf("app-server gateway 连接已切换，请重试")
		}
	}
	now := p.now()
	p.prunePendingThreadsLocked(now)
	if _, exists := p.pendingThreads[key]; !exists && len(p.pendingThreads) >= appServerGatewayPendingThreadMax {
		return p.pendingTrackingFullErrorLocked("gateway pending thread 请求过多")
	}
	if _, exists := p.pendingThreads[key]; exists {
		return fmt.Errorf("gateway pending thread 请求 id 重复")
	}
	p.nextPendingSeq++
	pending.pendingSeq = p.nextPendingSeq
	pending.createdAt = now
	p.pendingThreads[key] = pending
	return nil
}

func (p *appServerGatewayPolicy) prunePendingThreadsLocked(now time.Time) {
	for id, pending := range p.pendingThreads {
		if pending.managedWorktreePath != "" {
			// managed checkout 的 lease 不能因本地 TTL 自动释放：上游可能仍在
			// 创建/恢复 thread。只有明确响应、明确失败或 policy.close()
			// 才能证明该 cwd 不再处于未完成使用窗口。
			continue
		}
		if pending.method == "thread/fork" {
			// fork 是非幂等写请求，且旧 App Server 可能在任意时长后返回完整历史。
			// 固定 TTL 会让迟到响应绕过裁剪和新线程授权；只允许明确响应、失败
			// 或连接关闭释放。pending 总量上限继续约束异常连接的内存占用。
			continue
		}
		if !pending.expired && (pending.createdAt.IsZero() || now.Sub(pending.createdAt) > appServerGatewayPendingThreadTTL) {
			// 过期只改状态不删除：上游迟早会回这个 id，删掉登记就等于把迟到的
			// 全局列表、搜索结果原样放行。条目继续占用总量上限，响应或关闭时释放。
			pending.expired = true
			p.pendingThreads[id] = pending
		}
	}
}

// requestIDInFlight 判断请求 id 是否仍在等上游响应（含已超时的登记）。
func (p *appServerGatewayPolicy) requestIDInFlight(id *json.RawMessage) bool {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	now := p.now()
	p.prunePendingThreadsLocked(now)
	p.prunePendingClientRequestsLocked(now)
	return p.requestIDInFlightLocked(key)
}

func (p *appServerGatewayPolicy) requestIDInFlightLocked(key string) bool {
	if _, ok := p.pendingThreads[key]; ok {
		return true
	}
	_, ok := p.pendingClientRequests[key]
	return ok
}

// admitClientRequest 在任何登记或 lease 之前决定一条请求能否进入在途表。
// 响应只能按 id 认领：同 id 的两条请求同时在途时，先到的响应会被当成另一条处理，
// 所以 id 仍在途（含已超时）就拒绝复用。登记满载时不挤掉旧条目，理由同上。
func (p *appServerGatewayPolicy) admitClientRequest(id *json.RawMessage) error {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return nil
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	now := p.now()
	p.prunePendingThreadsLocked(now)
	p.prunePendingClientRequestsLocked(now)
	if p.requestIDInFlightLocked(key) {
		return fmt.Errorf("app-server request id 重复：同 id 的请求仍在等待上游响应")
	}
	if len(p.pendingClientRequests) >= appServerGatewayPendingClientRequestMax {
		return p.pendingTrackingFullErrorLocked("gateway pending client 请求过多")
	}
	return nil
}

// pendingTrackingFullErrorLocked 区分两种满载：登记都还在客户端等待期内时只拒绝
// 这条请求，回包后自然腾出位置；已有超时未回的登记时，上游很可能再也不会回，
// 继续拒绝会让连接永久不可用，改为要求重置连接。
func (p *appServerGatewayPolicy) pendingTrackingFullErrorLocked(message string) error {
	expired := 0
	for _, pending := range p.pendingThreads {
		if pending.expired {
			expired++
		}
	}
	for _, pending := range p.pendingClientRequests {
		if pending.expired {
			expired++
		}
	}
	if expired == 0 {
		return errors.New(message)
	}
	log.Printf("app-server gateway 在途登记已满且有超时未回的请求，重置连接 runtime=%s threads=%d requests=%d expired=%d",
		normalizeAppServerRuntimeID(p.runtimeID), len(p.pendingThreads), len(p.pendingClientRequests), expired)
	return errGatewayPendingTrackingExhausted
}

// unroutableResponseReason 在成功响应进入裁剪与授权前做认领检查，返回非空即整帧丢弃：
//   - late：登记已超过网关等待时长，客户端早已放弃，不再裁剪、登记或下发；
//     fork 与托管 worktree 的 pending thread 从不过期，仍按原路径处理；
//   - unmatched：本连接没有任何在途请求认领这个 id，例如 bridge 断线重放上一条
//     连接的响应，或同 id 的另一条响应已经先认领。
//
// 错误响应不带会话数据，仍走原路径释放登记并下发，broker 也靠它撤销启动占位。
func (p *appServerGatewayPolicy) unroutableResponseReason(frame *appServerGatewayFrame, clientRequest appServerGatewayPendingClientRequest, tracked bool) (string, appServerGatewayPendingThreadRequest) {
	key := gatewayRequestIDKey(frame.ID)
	if key == "" || len(frame.Error) > 0 {
		return "", appServerGatewayPendingThreadRequest{}
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	p.prunePendingThreadsLocked(now)
	p.pruneHistoryLocked(now)
	pending, ok := p.pendingThreads[key]
	if ok && pending.expired {
		// managed checkout 与 fork 从不过期，这里没有 lease 需要释放。
		delete(p.pendingThreads, key)
		return "late", pending
	}
	if ok {
		return "", appServerGatewayPendingThreadRequest{}
	}
	if _, history := p.pendingHistory[key]; history {
		return "", appServerGatewayPendingThreadRequest{}
	}
	if tracked && clientRequest.expired {
		return "late", appServerGatewayPendingThreadRequest{method: clientRequest.method, createdAt: clientRequest.createdAt}
	}
	if !tracked {
		return "unmatched", appServerGatewayPendingThreadRequest{}
	}
	return "", appServerGatewayPendingThreadRequest{}
}

func logGatewayDroppedResponse(runtimeID string, reason string, id *json.RawMessage, requestMethod string, pending appServerGatewayPendingThreadRequest) {
	method := pending.method
	if method == "" {
		method = requestMethod
	}
	waited := ""
	if !pending.createdAt.IsZero() {
		waited = time.Since(pending.createdAt).Round(time.Millisecond).String()
	}
	log.Printf("app-server gateway 丢弃上游响应 reason=%s runtime=%s method=%s id=%s waited=%s",
		reason, normalizeAppServerRuntimeID(runtimeID), method, sanitizeGatewayDiagnostic(gatewayRequestIDKey(id)), waited)
}

func (p *appServerGatewayPolicy) allowedThread(threadID string) (appServerGatewayAllowedThread, bool) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return appServerGatewayAllowedThread{}, false
	}
	now := p.now()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.router == nil {
		thread, ok := p.allowedThreads[threadID]
		if !ok {
			return appServerGatewayAllowedThread{}, false
		}
		return normalizeAllowedThreadRestrictionBits(thread), true
	}
	runtimeID := normalizeAppServerRuntimeID(p.runtimeID)
	if runtimeID == "" {
		runtimeID = "codex"
	}
	key := gatewayThreadCacheKey(runtimeID, threadID)
	p.router.gatewayThreadsMu.Lock()
	p.syncRestrictionEvictionEpochLocked(now)
	connThread, hasConn := p.allowedThreads[threadID]
	globalThread, hasMain, hasAnyGlobal := p.router.effectiveGatewayThreadLocked(key, now)
	if hasMain {
		if mainEntry, ok := p.router.gatewayThreads[key]; ok {
			mainEntry.lastSeen = now
			p.router.gatewayThreads[key] = mainEntry
		}
	}
	p.router.gatewayThreadsMu.Unlock()
	if !hasConn && !hasMain {
		return appServerGatewayAllowedThread{}, false
	}
	if !hasAnyGlobal {
		return normalizeAllowedThreadRestrictionBits(connThread), true
	}
	merged, ok := mergeHistoricalBaseline(connThread, hasConn, globalThread, hasAnyGlobal, hasMain)
	if !ok {
		return appServerGatewayAllowedThread{}, false
	}
	if hasConn && !hasMain {
		merged.id = connThread.id
		merged.runtimeID = connThread.runtimeID
		merged.cwd = connThread.cwd
		merged.scopeID = connThread.scopeID
		merged.pushSeededOnly = connThread.pushSeededOnly
		merged.autoTitleEligible = connThread.autoTitleEligible
	}
	return merged, true
}

func (r *Router) gatewayThread(runtimeID string, threadID string) (appServerGatewayAllowedThread, bool) {
	runtimeID = normalizeAppServerRuntimeID(runtimeID)
	if runtimeID == "" {
		runtimeID = "codex"
	}
	threadID = strings.TrimSpace(threadID)
	if threadID == "" || r == nil {
		return appServerGatewayAllowedThread{}, false
	}
	key := gatewayThreadCacheKey(runtimeID, threadID)
	now := time.Now()
	r.gatewayThreadsMu.Lock()
	defer r.gatewayThreadsMu.Unlock()
	eff, hasMain, _ := r.effectiveGatewayThreadLocked(key, now)
	if !hasMain {
		return appServerGatewayAllowedThread{}, false
	}
	// 全局授权表只服务断线重连的短期恢复；命中时刷新 lastSeen，让活跃 thread 不被容量裁剪误删。
	if mainEntry, ok := r.gatewayThreads[key]; ok {
		mainEntry.lastSeen = now
		r.gatewayThreads[key] = mainEntry
	}
	return eff, true
}

func (p *appServerGatewayPolicy) observeUpstreamFrame(messageType int, payload []byte) ([]byte, bool, *appServerGatewayPolicyError) {
	decision := p.observeUpstreamFrameDecision(messageType, payload)
	if decision.releasePins != nil {
		if decision.forward && decision.policyErr == nil {
			decision.releasePins(appServerHistoryMediaReadGrace)
		} else {
			decision.releasePins(0)
		}
	}
	return decision.forwardPayload, decision.forward, decision.policyErr
}

func (p *appServerGatewayPolicy) observeUpstreamFrameDecision(messageType int, payload []byte) upstreamFrameDecision {
	if messageType != websocket.TextMessage {
		return upstreamFrameDecision{forwardPayload: payload, forward: true}
	}
	var frame appServerGatewayFrame
	if err := json.Unmarshal(payload, &frame); err != nil {
		return upstreamFrameDecision{forwardPayload: payload, forward: true}
	}
	if strings.TrimSpace(frame.Method) != "" && frame.ID != nil {
		if !appServerServerRequestAllowed(p.runtimeID, frame.Method) {
			// 共享 App Server 可能产生 Desktop 私有反向请求。Mimi 不是该
			// 能力的 owner；保持沉默，由其他订阅入口处理，不向上游代替拒绝。
			return upstreamFrameDecision{forwardPayload: payload, forward: false}
		}
		if p.enforcesInboundThreadAuthorization() && !p.inboundServerRequestAllowed(frame.Params) {
			return upstreamFrameDecision{forwardPayload: payload, forward: false}
		}
		if strings.TrimSpace(frame.Method) == "item/tool/call" {
			claimKey, err := p.validateAndClaimMimiTaskCall(frame.Params)
			if err != nil {
				if err == errMimiTaskDynamicCallAbandoned {
					return upstreamFrameDecision{
						forwardPayload: payload,
						forward:        false,
						policyErr: &appServerGatewayPolicyError{
							id:      frame.ID,
							message: "dynamic task execution was interrupted before a response was available",
							data:    map[string]any{"reason": "mimi_task_owner_disconnected"},
						},
					}
				}
				return upstreamFrameDecision{forwardPayload: payload, forward: false}
			}
			if claimKey == "" {
				return upstreamFrameDecision{forwardPayload: payload, forward: false}
			}
			if err := p.rememberPendingServerRequestWithClaim(frame.ID, frame.Method, frame.Params, claimKey); err != nil {
				p.router.releaseMimiTaskDynamicClaim(claimKey, p)
				if errors.Is(err, errGatewayAmbiguousRPC) {
					return ambiguousServerRequestDecision()
				}
				return upstreamFrameDecision{
					forwardPayload: payload,
					forward:        false,
					policyErr:      &appServerGatewayPolicyError{id: frame.ID, message: err.Error()},
				}
			}
			return upstreamFrameDecision{forwardPayload: payload, forward: true}
		}
		if err := p.rememberPendingServerRequest(frame.ID, frame.Method, frame.Params); err != nil {
			if errors.Is(err, errGatewayAmbiguousRPC) {
				return ambiguousServerRequestDecision()
			}
			return upstreamFrameDecision{
				forwardPayload: payload,
				forward:        false,
				policyErr:      &appServerGatewayPolicyError{id: frame.ID, message: err.Error()},
			}
		}
		p.observeLiveActivityServerRequest(&frame)
		return upstreamFrameDecision{forwardPayload: payload, forward: true}
	}
	if strings.TrimSpace(frame.Method) != "" && frame.ID == nil {
		if p.runtimeID == "codex" && p.router.isAutoThreadTitleNotification(frame.Params) {
			return upstreamFrameDecision{forwardPayload: payload, forward: false}
		}
		if p.enforcesInboundThreadAuthorization() && !p.inboundNotificationAllowed(&frame) {
			return upstreamFrameDecision{forwardPayload: payload, forward: false}
		}
		p.notifyMessage(&frame)
		p.observeLiveActivityNotification(&frame)
		p.trackUpstreamTurnLifecycle(&frame)
		p.observeCodexExternalWatchNotification(&frame)
		p.observeThreadStatusDirectInputNotification(&frame)
		p.clearPendingServerRequestsForNotification(&frame)
		if filtered, changed := p.sanitizeReplayedServerRequests(payload, &frame); changed {
			payload = filtered
			_ = json.Unmarshal(payload, &frame)
		}
		if err := p.rememberReplayedServerRequests(&frame); errors.Is(err, errGatewayAmbiguousRPC) {
			return ambiguousServerRequestDecision()
		}
		if appServerRuntimeRedactsInlineImages(p.runtimeID) && appServerMediaRedactNotificationsEnabled() {
			if redacted, changed := p.router.redactInlineHistoryImagesInGatewayResponse(payload); changed {
				payload = redacted
			}
		}
		if p.enforcesInboundThreadAuthorization() && strings.TrimSpace(frame.Method) == "item/completed" {
			p.router.observeAgentProducedFiles(payload)
		}
		p.allowRelatedThreadsFromNotification(frame.Method, frame.Params)
		return upstreamFrameDecision{forwardPayload: payload, forward: true}
	}
	var forwardedHistory *appServerGatewayPendingHistoryRequest
	var notificationRequest appServerGatewayPendingClientRequest
	if strings.TrimSpace(frame.Method) == "" && frame.ID != nil {
		claim := p.claimUpstreamResponse(payload, &frame)
		notificationRequest = claim.clientRequest
		if claim.dropReason != "" {
			if claim.dropReason == "late" && (notificationRequest.method == "turn/start" || notificationRequest.method == "thread/queue/add") {
				p.observeCodexReceipt(notificationRequest, &frame)
			}
			logGatewayDroppedResponse(p.runtimeID, claim.dropReason, frame.ID, claim.clientRequest.method, claim.droppedPending)
			return upstreamFrameDecision{forwardPayload: payload, forward: false}
		}
		if claim.validThreadListRPCError {
			redactOnly := claim.hasPendingHistory && claim.pendingHistory.redactOnly
			if !redactOnly && appServerGatewayHistoryResponseCapBytes > 0 && len(payload) > appServerGatewayHistoryResponseCapBytes {
				if claim.hasPendingHistory {
					p.recordHistoryResponseMetrics(claim.pendingHistory.method, len(payload), true)
					return upstreamFrameDecision{
						policyErr:     p.historyResponseTooLargeError(frame.ID, claim.pendingHistory, len(payload)),
						targetSinkGen: claim.targetSinkGen,
					}
				}
				return upstreamFrameDecision{
					policyErr:     malformedThreadListPolicyError(frame.ID, "thread/list 错误响应过大，已被网关拦截"),
					targetSinkGen: claim.targetSinkGen,
				}
			}
			return upstreamFrameDecision{
				forwardPayload: payload,
				forward:        true,
				targetSinkGen:  claim.targetSinkGen,
			}
		}
		if claim.threadListBinding != nil {
			decision := p.processPendingThreadListResponse(payload, frame, *claim.threadListBinding)
			if decision.forward && decision.policyErr == nil && p.enforcesInboundThreadAuthorization() {
				p.router.observeAgentProducedFiles(decision.forwardPayload)
			}
			return decision
		}
		if gatewayFrameIsResponse(&frame) {
			clientRequest := claim.clientRequest
			if clientRequest.expired {
				clientRequest.method = ""
			}
			p.rememberAccountTokenUsageResponse(&frame, clientRequest.method, p.now())
			if claim.hasPendingHistory {
				pending := claim.pendingHistory
				if len(frame.Error) == 0 && len(frame.Result) > 0 {
					if upstreamHistoryPageHasManifest(pending.method, frame.Result) {
						p.forgetPending(frame.ID)
						return upstreamFrameDecision{
							policyErr:     &appServerGatewayPolicyError{id: frame.ID, message: "上游历史页包含保留字段", target: "client"},
							targetSinkGen: pending.artifactSinkGen,
						}
					}
					if redacted, changed := p.router.redactInlineHistoryImagesInGatewayResponse(payload); changed {
						payload = redacted
					}
					overHardCap := appServerGatewayHistoryResponseCapBytes > 0 && len(payload) > appServerGatewayHistoryResponseCapBytes
					if !pending.redactOnly && (overHardCap || len(payload) > appServerHistoryInlinePageBytes) {
						// 按回合分页仍会携带很大的工具输出；在耗尽网络与手机解析预算前，
						// 复用按需读取。问答正文保持完整，不等到 5 MiB 硬上限才减负。
						minimumItemBytes := appServerHistoryInlineOutputBytes
						if overHardCap {
							minimumItemBytes = appServerHistoryOutputMinItemBytes
						}
						if dehydrated, changed := p.router.dehydrateHistoryOutputs(payload, minimumItemBytes); changed {
							payload = dehydrated
						}
					}
				}
				blocked := !pending.redactOnly && len(frame.Error) == 0 && len(frame.Result) > 0 && appServerGatewayHistoryResponseCapBytes > 0 && len(payload) > appServerGatewayHistoryResponseCapBytes
				if blocked && pending.limit == 1 {
					if decision, handled := p.chunkSingleHistoryPage(payload, frame, claim); handled {
						return decision
					}
				}
				p.recordHistoryResponseMetrics(pending.method, len(payload), blocked)
				if !pending.redactOnly {
					if blocked {
						// 被 cap 阻断的响应从未写回 iPad，不能计入保护下行链路的历史预算：
						// 否则这次未转发的大 full（如 9.78MB）会打满全局/本 key 响应预算，
						// 让紧随其后的小 summary 回退被 history_budget_limited 饿死，也会挡住
						// 后续 full 自适应缩页重试。这里只保留诊断指标，不消耗下载预算。
						p.forgetPending(frame.ID)
						return upstreamFrameDecision{
							forwardPayload: payload,
							forward:        false,
							policyErr: &appServerGatewayPolicyError{
								id:      frame.ID,
								message: fmt.Sprintf("%s history response 过大（%d bytes > %d bytes），gateway 已阻断；请降低 limit/itemsView 或改用分页读取", pending.method, len(payload), appServerGatewayHistoryResponseCapBytes),
								data: gatewayPolicyErrorData("history_response_too_large", appServerGatewayHistoryBudgetWindow, map[string]any{
									"method":           pending.method,
									"threadId":         pending.threadID,
									"cwd":              pending.cwd,
									"itemsView":        pending.itemsView,
									"responseBytes":    len(payload),
									"maxResponseBytes": appServerGatewayHistoryResponseCapBytes,
								}),
								target:                 "client",
								historyResponseBlocked: true,
							},
						}
					}
					p.recordHistoryResponseBudget(pending, len(payload))
					if len(frame.Error) == 0 {
						p.rememberHistoryContinuation(pending, frame.Result)
					}
				}
				if len(frame.Error) == 0 && p.enforcesInboundThreadAuthorization() {
					forwardedHistory = &pending
				}
			}
		}
	}
	forwardPayload, forward, policyErr := p.finishUpstreamThreadResponse(payload, frame)
	if forward && policyErr == nil && notificationRequest.notificationThread != "" {
		p.observeCodexReceipt(notificationRequest, &frame)
	}
	// 会话引用授权只能来自最终真正转发给客户端的历史：thread/read 作用域校验、
	// list/search 裁剪都通过之后才登记，被拒绝或阻断的响应不能留下文件授权。
	var releasePins func(time.Duration)
	if forwardedHistory != nil && forward && policyErr == nil {
		forwardPayload, releasePins = p.restoreHistoryScreenshots(forwardPayload, *forwardedHistory)
		p.router.observeAgentProducedFiles(forwardPayload)
		p.recordHistoryTurnOutcomes(forwardPayload, *forwardedHistory)
		p.prepareForkHTMLProof(forwardPayload, forwardedHistory)
	}
	return upstreamFrameDecision{
		forwardPayload:  forwardPayload,
		releasePins:     releasePins,
		artifactHistory: forwardedHistory,
		forward:         forward,
		policyErr:       policyErr,
	}
}

// finishUpstreamThreadResponse 处理 thread 类响应的授权校验与裁剪，返回最终转发的 payload。
func (p *appServerGatewayPolicy) finishUpstreamThreadResponse(payload []byte, frame appServerGatewayFrame) ([]byte, bool, *appServerGatewayPolicyError) {
	if !p.hasPendingThreadResponses() {
		return payload, true, nil
	}
	if frame.ID == nil || len(frame.Result) == 0 || len(frame.Error) > 0 {
		p.forgetPending(frame.ID)
		return payload, true, nil
	}
	key := gatewayRequestIDKey(frame.ID)
	if key == "" {
		return payload, true, nil
	}
	p.mu.Lock()
	pending, ok := p.pendingThreads[key]
	p.mu.Unlock()
	if !ok {
		return payload, true, nil
	}
	if pending.method == "thread/search" {
		rewritten, threads, err := p.sanitizeThreadSearchResponse(payload, pending)
		if err != nil {
			p.forgetPending(frame.ID)
			return payload, false, &appServerGatewayPolicyError{
				id: frame.ID, message: err.Error(), target: "client",
			}
		}
		if !p.completePendingThreadResponse(key, pending, threads) {
			return payload, false, nil
		}
		return rewritten, true, nil
	}
	if pending.method == "thread/list" {
		var claimVer uint64
		if p.router != nil {
			p.router.gatewayThreadsMu.Lock()
			p.router.nextGatewayThreadDirectInputVersion++
			claimVer = p.router.nextGatewayThreadDirectInputVersion
			p.router.gatewayThreadsMu.Unlock()
		}
		decision := p.processPendingThreadListResponse(payload, frame, threadListRequestBinding{
			key:                     key,
			frameID:                 frame.ID,
			pendingThread:           pending,
			claimDirectInputVersion: claimVer,
		})
		if decision.releasePins != nil {
			if decision.forward && decision.policyErr == nil {
				decision.releasePins(appServerHistoryMediaReadGrace)
			} else {
				decision.releasePins(0)
			}
		}
		return decision.forwardPayload, decision.forward, decision.policyErr
	}
	if pending.statusProbe {
		if !p.completePendingThreadResponse(key, pending, nil) {
			return nil, false, nil
		}
		return p.desktopProbeResponse(frame, pending)
	}
	if pending.method == "thread/turns/list" || pending.method == "thread/items/list" {
		p.completePendingThreadResponse(key, pending, p.relatedThreadsFromResult(frame.Result, pending))
		return payload, true, nil
	}
	if pending.method == "thread/fork" {
		rewritten, result, err := sanitizeThreadForkResponse(payload)
		if err != nil {
			p.forgetPending(frame.ID)
			return payload, false, &appServerGatewayPolicyError{
				id: frame.ID, message: err.Error(), target: "client",
			}
		}
		p.completePendingThreadResponse(key, pending, p.threadsFromResult(result, pending))
		return rewritten, true, nil
	}
	if pending.method == "thread/read" {
		if err := p.validateReadOnlyThreadResponse(frame.Result, pending); err != nil {
			p.forgetPending(frame.ID)
			return payload, false, &appServerGatewayPolicyError{
				id:      frame.ID,
				message: err.Error(),
				data: gatewayPolicyErrorData("thread_read_scope_mismatch", 0, map[string]any{
					"threadId": pending.threadID,
				}),
				target: "client",
			}
		}
		// 先按本次最新响应更新授权缓存（含目录恢复后解除 cwdMissing/readOnly 状态），
		// 再按最新缓存决定是否强制只读，避免目录恢复后详情仍被旧缺失缓存卡在只读（C14）。
		p.completePendingThreadResponse(key, pending, p.threadsFromResult(frame.Result, pending))
		payload = p.enforceReadOnlyThreadResponse(payload, pending)
		if !pending.appServerOnly {
			payload = p.observeCodexThreadReadWriterHolder(payload, pending.threadID)
		}
		return payload, true, nil
	}
	p.completePendingThreadResponse(key, pending, p.threadsFromResult(frame.Result, pending))
	p.observeCodexLoadedThreadResponse(pending.method, frame.Result, pending.threadID)
	// 成功响应先把 thread 写入连接级与全局 gateway 授权表，再释放
	// pending-use。转换期间至少有一种保护存在，cleanup 看不到可删除窗口。
	return payload, true, nil
}

func (p *appServerGatewayPolicy) trackUpstreamTurnLifecycle(frame *appServerGatewayFrame) {
	if p == nil || frame == nil || gatewayErrorWillRetry(frame) {
		return
	}
	p.observeTurnOutcomeNotification(frame)
	method := strings.TrimSpace(frame.Method)
	if method != "turn/started" && method != "turn/completed" && method != "thread/closed" && method != "error" {
		return
	}
	threadID, _, _ := appServerGatewayServerRequestScope(frame.Params)
	if threadID == "" {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.activeServerTurns == nil {
		p.activeServerTurns = map[string]struct{}{}
	}
	if method == "turn/started" {
		p.activeServerTurns[threadID] = struct{}{}
	} else {
		delete(p.activeServerTurns, threadID)
	}
}

func (p *appServerGatewayPolicy) approvalObservationSnapshot() (
	map[string]struct{},
	map[string]appServerGatewayPendingServerRequest,
) {
	active := map[string]struct{}{}
	pending := map[string]appServerGatewayPendingServerRequest{}
	if p == nil {
		return active, pending
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.prunePendingServerRequestsLocked(time.Now())
	for threadID := range p.activeServerTurns {
		active[threadID] = struct{}{}
	}
	for requestID, request := range p.pendingServerRequests {
		pending[requestID] = request
	}
	return active, pending
}

// hasAuthorizedThreadRoute 只看本连接已经建立的授权。observer 可以据此继续读取
// 同一 bridge 的状态广播，但不能借全局缓存扩大到这条连接从未见过的 thread。
func (p *appServerGatewayPolicy) hasAuthorizedThreadRoute() bool {
	if p == nil {
		return false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.allowedThreads) > 0
}

// locallyAllowsThread 不回退 Router 全局缓存。共享 Claude bridge 会把状态广播给
// 多条连接；observer 只能接收断线前由本连接建立授权的 thread。
func (p *appServerGatewayPolicy) locallyAllowsThread(threadID string) bool {
	if p == nil || strings.TrimSpace(threadID) == "" {
		return false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	_, ok := p.allowedThreads[threadID]
	return ok
}

func sanitizeThreadForkResponse(payload []byte) ([]byte, json.RawMessage, error) {
	var response map[string]json.RawMessage
	if err := json.Unmarshal(payload, &response); err != nil {
		return nil, nil, fmt.Errorf("thread/fork response 无效")
	}
	var result map[string]json.RawMessage
	if raw := response["result"]; len(raw) == 0 || json.Unmarshal(raw, &result) != nil {
		return nil, nil, fmt.Errorf("thread/fork response.result 必须是对象")
	}
	var thread map[string]json.RawMessage
	if raw := result["thread"]; len(raw) == 0 || json.Unmarshal(raw, &thread) != nil {
		return nil, nil, fmt.Errorf("thread/fork response.thread 必须是对象")
	}
	// excludeTurns 是主路径；这里再做响应侧兜底，避免旧 App Server
	// 忽略该字段时把完整历史写向移动端并阻塞同连接上的后续小 RPC。
	thread["turns"] = json.RawMessage(`[]`)
	threadRaw, err := json.Marshal(thread)
	if err != nil {
		return nil, nil, fmt.Errorf("thread/fork response.thread 无法裁剪")
	}
	result["thread"] = threadRaw
	resultRaw, err := json.Marshal(result)
	if err != nil {
		return nil, nil, fmt.Errorf("thread/fork response.result 无法裁剪")
	}
	response["result"] = resultRaw
	rewritten, err := json.Marshal(response)
	if err != nil {
		return nil, nil, fmt.Errorf("thread/fork response 无法裁剪")
	}
	return rewritten, resultRaw, nil
}

// 下行门禁适用于我们自己拥有的几条 runtime。未知 runtime 保持既有透传语义
// （见 TestAppServerGatewayNotificationRedactsInlineImagesForCodexAndClaude 的
// unknown-runtime-passthrough 子用例）：那是一个独立的产品决定，新接入 runtime 时
// 应当显式纳入这里，而不是靠这个函数悄悄改变语义。
func (p *appServerGatewayPolicy) enforcesInboundThreadAuthorization() bool {
	switch normalizeAppServerRuntimeID(p.runtimeID) {
	case appServerRuntimeCodexID, appServerRuntimeClaudeID, appServerRuntimeAgyID, appServerRuntimePiID:
		return true
	default:
		return false
	}
}

// 无 thread 归属、因而无法按 thread 授权的全局通知。Codex 与 Claude 共用这一份：
// Claude bridge 目前只发其中的 account/rateLimits/updated，多出的两条它不会发，
// 放在这里不扩大暴露面。新增任何全局通知都必须显式登记，否则会被静默丢弃。
var inboundGlobalNotificationMethods = map[string]struct{}{
	"account/rateLimits/updated":      {},
	"mcpServer/startupStatus/updated": {},
	"deprecationNotice":               {},
}

func (p *appServerGatewayPolicy) inboundServerRequestAllowed(rawParams json.RawMessage) bool {
	threadID, _, _ := appServerGatewayServerRequestScope(rawParams)
	_, ok := p.allowedThread(threadID)
	return ok
}

func (p *appServerGatewayPolicy) inboundNotificationAllowed(frame *appServerGatewayFrame) bool {
	method := strings.TrimSpace(frame.Method)
	if method == "_mimi/pi/threadListChanged" {
		// 只允许提示已授权目录重新拉取列表。新会话仍须经 thread/list 响应授权。
		params, err := decodeGatewayParams(frame.Params)
		cwd, _ := params["cwd"].(string)
		if normalizeAppServerRuntimeID(p.runtimeID) != appServerRuntimePiID || p.router == nil ||
			err != nil || len(params) != 1 || !filepath.IsAbs(cwd) {
			return false
		}
		scope, ok := p.router.gatewayReadOnlyScopeForHistoryPath(cwd)
		return ok && scope.realPath == cwd
	}
	if _, ok := inboundGlobalNotificationMethods[method]; ok {
		return true
	}
	// serverRequest/replay 是 Claude 重连时的挂起请求信封，顶层没有 threadId：
	// 授权必须按 outstanding 条目逐个判定（见 sanitizeReplayedServerRequests）。
	// 整帧丢弃会打断重连恢复，整帧放行又会泄露未授权 thread 的挂起请求。
	if method == claudeBridgeServerRequestReplayMethod {
		return true
	}
	if method == "serverRequest/resolved" {
		return p.inboundResolvedNotificationAllowed(frame.Params)
	}
	threadID := appServerGatewayThreadIDFromParams(frame.Params)
	if method == "thread/readState/changed" {
		return p.allowReadStateNotification(frame.Params)
	}
	if method == "thread/started" {
		return p.allowInboundStartedThread(frame.Params, threadID)
	}
	_, ok := p.allowedThread(threadID)
	return ok
}

func appServerGatewayThreadIDFromParams(rawParams json.RawMessage) string {
	params, err := decodeGatewayParams(rawParams)
	if err != nil {
		return ""
	}
	for _, key := range []string{"threadId", "thread_id", "sessionId", "session_id", "conversationId", "conversation_id"} {
		if threadID, _ := gatewayStringParam(params, key); threadID != "" {
			return threadID
		}
	}
	if thread, ok := params["thread"].(map[string]any); ok {
		for _, key := range []string{"id", "threadId", "thread_id", "sessionId", "session_id"} {
			if threadID, _ := gatewayStringParam(thread, key); threadID != "" {
				return threadID
			}
		}
	}
	return ""
}

func (p *appServerGatewayPolicy) allowInboundStartedThread(rawParams json.RawMessage, threadID string) bool {
	params, err := decodeGatewayParams(rawParams)
	if err != nil || threadID == "" || p.router == nil {
		return false
	}
	// 共享 App Server 会把其他本地客户端创建的 thread 广播到所有连接。
	// cwd 白名单只能证明目录可访问，不能证明这个 thread 属于当前 Bearer
	// Token。新 thread 必须先通过本连接请求的响应进入授权表；这里仅校验并
	// 转发已经授权的 thread/started，避免跨客户端把广播误登记为本连接会话。
	allowed, ok := p.allowedThread(threadID)
	if !ok {
		return false
	}
	thread, _ := params["thread"].(map[string]any)
	cwd, _ := gatewayStringParam(thread, "cwd")
	if cwd == "" {
		cwd, _ = gatewayStringParam(thread, "path")
	}
	if cwd == "" {
		cwd, _ = gatewayStringParam(params, "cwd")
	}
	if cwd == "" || cwd != strings.TrimSpace(cwd) || !filepath.IsAbs(cwd) {
		return false
	}
	scope, ok := p.router.gatewayScopeForPath(cwd)
	if !ok || scope.id != allowed.scopeID {
		return false
	}
	return true
}

func (p *appServerGatewayPolicy) inboundResolvedNotificationAllowed(rawParams json.RawMessage) bool {
	threadID, _, _ := appServerGatewayServerRequestScope(rawParams)
	if threadID != "" {
		_, ok := p.allowedThread(threadID)
		return ok
	}
	for _, key := range gatewayResolutionRequestKeys(rawParams) {
		p.mu.Lock()
		p.prunePendingServerRequestsLocked(time.Now())
		pending, ok := p.pendingServerRequests[key]
		owner := pending.threadID
		if !ok {
			owner = p.submittedOwners[key].threadID
		}
		p.mu.Unlock()
		if owner != "" {
			_, allowed := p.allowedThread(owner)
			return allowed
		}
	}
	return false
}

func gatewayResolutionRequestKeys(rawParams json.RawMessage) []string {
	var params struct {
		RequestID  json.RawMessage `json:"requestId"`
		RequestID2 json.RawMessage `json:"request_id"`
		ID         json.RawMessage `json:"id"`
	}
	if json.Unmarshal(rawParams, &params) != nil {
		return nil
	}
	for _, raw := range []json.RawMessage{params.RequestID, params.RequestID2, params.ID} {
		if len(raw) > 0 {
			return []string{gatewayRequestIDKey(&raw)}
		}
	}
	return nil
}

func (p *appServerGatewayPolicy) enforceReadOnlyThreadResponse(payload []byte, pending appServerGatewayPendingThreadRequest) []byte {
	threadID := pending.threadID
	allowed, ok := p.allowedThread(threadID)
	denyDirectInput := ok && (allowed.readOnly || allowed.explicitDirectInputDenied || (allowed.directInputKnown && !allowed.canAcceptDirectInput))
	if !denyDirectInput && !pending.appServerOnly {
		return payload
	}
	var response map[string]any
	decoder := json.NewDecoder(bytes.NewReader(payload))
	decoder.UseNumber()
	if decoder.Decode(&response) != nil {
		return payload
	}
	result, ok := response["result"].(map[string]any)
	if !ok {
		return payload
	}
	thread, ok := result["thread"].(map[string]any)
	if !ok {
		return payload
	}
	actualID, _ := gatewayStringParam(thread, "id")
	if actualID == "" {
		actualID, _ = gatewayStringParam(thread, "threadId")
	}
	if actualID != "" && actualID != strings.TrimSpace(threadID) {
		return payload
	}
	if pending.appServerOnly {
		clearGatewayDesktopAnnotations(thread)
	}
	if denyDirectInput {
		thread["canAcceptDirectInput"] = false
	}
	if allowed.readOnly {
		annotation, _ := thread["mimiRemote"].(map[string]any)
		if annotation == nil {
			annotation = map[string]any{}
		}
		annotation["readOnly"] = true
		if allowed.cwdMissing {
			thread["cwdMissing"] = true
			annotation["cwdMissing"] = true
		}
		thread["mimiRemote"] = annotation
	}
	rewritten, err := json.Marshal(response)
	if err != nil {
		return payload
	}
	return rewritten
}

func (p *appServerGatewayPolicy) validateReadOnlyThreadResponse(
	raw json.RawMessage,
	pending appServerGatewayPendingThreadRequest,
) error {
	allowed, ok := p.allowedThread(pending.threadID)
	needValidation := pending.requireReadValidation || (ok && (allowed.readOnly || allowed.pushSeededOnly))
	if !needValidation {
		return nil
	}
	expectedScopeID := strings.TrimSpace(pending.expectedReadScopeID)
	allowMissingFallback := pending.expectedReadCWDMissing
	if ok {
		if expectedScopeID == "" {
			expectedScopeID = strings.TrimSpace(allowed.scopeID)
		}
		allowMissingFallback = allowMissingFallback || allowed.cwdMissing
	}

	// receiverThreadIds 只提供关联线索，不能证明子 Thread 自身仍位于父会话作用域。
	// 对只读或推送补种 Thread 的读取都重新核对响应中的真实身份与 cwd（即使缓存条目在读期间被淘汰）；
	// 缺失或跨作用域时 fail-closed，避免绕过推送只读门禁或读取未授权目录中的会话正文。
	var result struct {
		Thread appServerGatewayThreadWire `json:"thread"`
	}
	if err := json.Unmarshal(raw, &result); err != nil {
		return fmt.Errorf("thread/read 返回的只读子会话无法完成作用域校验")
	}
	threadIDRaw := firstNonEmptyRaw(result.Thread.ID, result.Thread.ThreadID, result.Thread.SessionID)
	threadID := strings.TrimSpace(threadIDRaw)
	if threadID == "" || threadID != threadIDRaw || threadID != strings.TrimSpace(pending.threadID) {
		return fmt.Errorf("thread/read 返回的只读子会话身份与请求不一致")
	}
	cwdRaw := firstNonEmptyRaw(result.Thread.CWD, result.Thread.Path)
	cwd := strings.TrimSpace(cwdRaw)
	if cwd == "" || cwd != cwdRaw || !filepath.IsAbs(cwd) || p.router == nil {
		return fmt.Errorf("thread/read 返回的只读子会话缺少可验证的 cwd")
	}
	scope, ok := p.router.gatewayScopeForPath(cwd)
	if !ok && allowMissingFallback {
		scope, ok = p.router.gatewayReadOnlyScopeForHistoryPath(cwd)
	}
	if !ok || expectedScopeID == "" || scope.id != expectedScopeID {
		return fmt.Errorf("thread/read 返回的只读子会话不在授权作用域")
	}
	if !scope.missing {
		info, err := os.Stat(scope.realPath)
		if err != nil || !info.IsDir() {
			return fmt.Errorf("thread/read 返回的只读子会话 cwd 不可用")
		}
	}
	return nil
}

func copyGatewayRawFields(src map[string]json.RawMessage, keys ...string) map[string]any {
	dst := make(map[string]any, len(keys))
	for _, key := range keys {
		if raw, ok := src[key]; ok {
			dst[key] = raw
		}
	}
	return dst
}

func (p *appServerGatewayPolicy) sanitizeThreadSearchResponse(payload []byte, pending appServerGatewayPendingThreadRequest) ([]byte, []appServerGatewayAllowedThread, error) {
	var response map[string]json.RawMessage
	if err := json.Unmarshal(payload, &response); err != nil {
		return nil, nil, fmt.Errorf("thread/search response 无效")
	}
	var resultFields map[string]json.RawMessage
	if raw := response["result"]; len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) || json.Unmarshal(raw, &resultFields) != nil {
		return nil, nil, fmt.Errorf("thread/search response.result 必须是对象")
	}
	dataRaw, ok := resultFields["data"]
	if !ok || bytes.Equal(bytes.TrimSpace(dataRaw), []byte("null")) {
		return nil, nil, fmt.Errorf("thread/search response.data 必须是数组")
	}
	var rawItems []json.RawMessage
	if err := json.Unmarshal(dataRaw, &rawItems); err != nil {
		return nil, nil, fmt.Errorf("thread/search response.data 必须是数组")
	}

	limit := int64(appServerGatewayThreadSearchMaxLimit)
	if pending.responseLimitSet {
		limit = pending.responseLimit
	}
	if limit < 0 || limit > appServerGatewayThreadSearchMaxLimit {
		limit = appServerGatewayThreadSearchMaxLimit
	}
	safeItems := make([]map[string]any, 0, min(len(rawItems), int(limit)))
	allowedThreads := make([]appServerGatewayAllowedThread, 0, cap(safeItems))
	for _, rawItem := range rawItems {
		if int64(len(safeItems)) >= limit {
			break
		}
		var item map[string]json.RawMessage
		if json.Unmarshal(rawItem, &item) != nil {
			continue
		}
		var snippet string
		if raw := item["snippet"]; len(raw) == 0 || json.Unmarshal(raw, &snippet) != nil {
			continue
		}
		threadRaw := item["thread"]
		var thread appServerGatewayThreadWire
		if len(threadRaw) == 0 || bytes.Equal(bytes.TrimSpace(threadRaw), []byte("null")) || json.Unmarshal(threadRaw, &thread) != nil {
			continue
		}
		threadID := strings.TrimSpace(thread.ID)
		cwd := strings.TrimSpace(thread.CWD)
		// 0.147.0 schema 要求 Thread.id 与绝对 cwd。不能让 filepath.Abs 把相对路径
		// 悄悄解释成 agentd 当前目录，也不能把 trim 后与客户端看到值不同的 thread 登记进授权表。
		if threadID == "" || threadID != thread.ID || cwd == "" || cwd != thread.CWD || !filepath.IsAbs(cwd) {
			continue
		}
		scope, ok := p.router.gatewayScopeForPath(cwd)
		if !ok {
			continue
		}
		info, err := os.Stat(scope.realPath)
		if err != nil || !info.IsDir() {
			continue
		}
		safeItems = append(safeItems, map[string]any{
			"thread":  threadRaw,
			"snippet": snippet,
		})
		allowedThreads = append(allowedThreads, appServerGatewayAllowedThread{
			id: threadID, runtimeID: normalizeAppServerRuntimeID(p.runtimeID), cwd: scope.realPath, scopeID: scope.id,
		})
	}

	// 只重建协议声明字段：被过滤条目的 snippet 与 result 级未知字段都不会残留在下行 JSON。
	safeResult := map[string]any{"data": safeItems}
	copyGatewaySearchCursor(safeResult, resultFields, "nextCursor")
	copyGatewaySearchCursor(safeResult, resultFields, "backwardsCursor")
	safeResponse := map[string]any{
		"jsonrpc": "2.0",
		"id":      response["id"],
		"result":  safeResult,
	}
	rewritten, err := json.Marshal(safeResponse)
	if err != nil {
		return nil, nil, fmt.Errorf("重写 thread/search response 失败：%w", err)
	}
	return rewritten, allowedThreads, nil
}

func copyGatewaySearchCursor(dst map[string]any, src map[string]json.RawMessage, key string) {
	raw, ok := src[key]
	if !ok {
		return
	}
	if bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		dst[key] = nil
		return
	}
	var cursor string
	if json.Unmarshal(raw, &cursor) == nil {
		dst[key] = cursor
	}
}

func appServerServerRequestAllowed(runtimeID string, method string) bool {
	// Codex 与 Claude 都只开放 iOS 已实现的反向请求。bridge 是外部进程，未知方法同样必须
	// fail closed，避免移动端无法响应时让 Claude turn 永久等待。
	method = strings.TrimSpace(method)
	if method == "item/tool/call" {
		return normalizeAppServerRuntimeID(runtimeID) == "codex"
	}
	// 登记表声明了更窄的反向集合时以登记表为准：Harness 只经审批与结构化追问两条
	// waterfall 向客户端发起交互，不能因为共用一份全局白名单就继承 MCP elicitation 等入口。
	if spec, ok := appServerRuntimeSpecFor(runtimeID); ok && spec.ServerRequestMethods != nil {
		_, allowed := spec.ServerRequestMethods[method]
		return allowed
	}
	_, ok := appServerAllowedServerRequestMethods[method]
	return ok
}

// 直播 turn 事件里的内联图（imageGeneration 裸 base64、mcpToolCall/dynamicToolCall
// 图片 result、data:image URL）在 codex 和 claude 两条 runtime 上形状一致，都会把
// 大 base64 顺着 WS + 隧道推一遍。两条链路统一改写成短 URL，避免 Claude 通道漏改导致
// 带宽打满或单帧撞 gateway cap。其它未知
// runtime 仍保持原样透传，不改既有语义。
func appServerRuntimeRedactsInlineImages(runtimeID string) bool {
	switch normalizeAppServerRuntimeID(runtimeID) {
	case appServerRuntimeCodexID, appServerRuntimeClaudeID, appServerRuntimeAgyID, appServerRuntimePiID:
		return true
	default:
		return false
	}
}

func appServerMediaRedactNotificationsEnabled() bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(appServerMediaRedactNotifyEnv))) {
	case "0", "false", "off", "no":
		return false
	default:
		return true
	}
}

func gatewayFrameIsResponse(frame *appServerGatewayFrame) bool {
	return frame != nil &&
		strings.TrimSpace(frame.Method) == "" &&
		frame.ID != nil &&
		(len(frame.Result) > 0 || len(frame.Error) > 0)
}

// rememberPendingClientRequest 登记一条即将转发给上游的请求。成功响应要由这张表、
// pendingThreads 或 pendingHistory 认领，都对不上就丢弃（见 unroutableResponseReason）。
func (p *appServerGatewayPolicy) rememberPendingClientRequest(id *json.RawMessage, method string, params map[string]any) {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	now := p.now()
	p.prunePendingClientRequestsLocked(now)
	if p.pendingClientRequests == nil {
		p.pendingClientRequests = map[string]appServerGatewayPendingClientRequest{}
	}
	// 容量与 id 复用已在 admitClientRequest 把关；这里不再淘汰任何条目。
	request := appServerGatewayPendingClientRequest{method: method, createdAt: now}
	if p.runtimeID == appServerRuntimeCodexID && p.router != nil && p.router.codexNotifications != nil {
		switch method {
		case "turn/start", "thread/queue/add", "thread/resume", "thread/read":
			request.notificationThread, _ = gatewayStringParam(params, "threadId")
			request.notificationClient, _ = gatewayStringParam(params, "clientUserMessageId")
		}
	}
	p.pendingClientRequests[key] = request
}

func (p *appServerGatewayPolicy) consumePendingClientRequest(id *json.RawMessage) (appServerGatewayPendingClientRequest, bool) {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return appServerGatewayPendingClientRequest{}, false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.prunePendingClientRequestsLocked(p.now())
	request, ok := p.pendingClientRequests[key]
	if ok {
		delete(p.pendingClientRequests, key)
	}
	return request, ok
}

func (p *appServerGatewayPolicy) prunePendingClientRequestsLocked(now time.Time) {
	for id, pending := range p.pendingClientRequests {
		if !pending.expired && (pending.createdAt.IsZero() || now.Sub(pending.createdAt) > appServerGatewayPendingClientRequestTTL) {
			// 与 pendingThreads 相同：超时只标记，删除会让仍可能回包的 id 被复用。
			pending.expired = true
			p.pendingClientRequests[id] = pending
		}
	}
}

// rememberReplayedServerRequests re-registers the server requests a resident
// bridge reports as still unanswered when a connection attaches.
//
// The pending table is per-connection, but the requests it guards are not:
// the bridge holds an approval prompt open across a disconnect, and announces
// the survivors in a `serverRequest/replay` notification. That frame carries
// no JSON-RPC id of its own, so without this the ids inside it were never
// registered and `validateClientResponse` rejected the user's answer as "not
// issued by app-server" — the prompt would come back after a reconnect and
// then refuse to be answered.
// sanitizeReplayedServerRequests 把 serverRequest/replay 的 outstanding 裁剪到
// 当前连接已授权的 thread。信封本身要保留：它是 Claude 重连恢复挂起审批与补充
// 信息卡的唯一通道，整帧丢掉会让用户重连后永远等不到那张卡。
func (p *appServerGatewayPolicy) sanitizeReplayedServerRequests(payload []byte, frame *appServerGatewayFrame) ([]byte, bool) {
	if !p.enforcesInboundThreadAuthorization() ||
		strings.TrimSpace(frame.Method) != claudeBridgeServerRequestReplayMethod ||
		len(frame.Params) == 0 {
		return payload, false
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(frame.Params, &params) != nil {
		return payload, false
	}
	rawOutstanding, ok := params["outstanding"]
	if !ok {
		return payload, false
	}
	var entries []json.RawMessage
	if json.Unmarshal(rawOutstanding, &entries) != nil {
		return payload, false
	}
	kept := make([]json.RawMessage, 0, len(entries))
	for _, entry := range entries {
		var scoped struct {
			Params json.RawMessage `json:"params"`
		}
		if json.Unmarshal(entry, &scoped) != nil {
			continue
		}
		if !p.inboundServerRequestAllowed(scoped.Params) {
			continue
		}
		kept = append(kept, entry)
	}
	if len(kept) == len(entries) {
		return payload, false
	}
	rewrittenOutstanding, err := json.Marshal(kept)
	if err != nil {
		return payload, false
	}
	params["outstanding"] = rewrittenOutstanding
	rewrittenParams, err := json.Marshal(params)
	if err != nil {
		return payload, false
	}
	var envelope map[string]json.RawMessage
	if json.Unmarshal(payload, &envelope) != nil {
		return payload, false
	}
	envelope["params"] = rewrittenParams
	rewritten, err := json.Marshal(envelope)
	if err != nil {
		return payload, false
	}
	return rewritten, true
}

func (p *appServerGatewayPolicy) rememberReplayedServerRequests(frame *appServerGatewayFrame) error {
	if strings.TrimSpace(frame.Method) != claudeBridgeServerRequestReplayMethod || len(frame.Params) == 0 {
		return nil
	}
	var params struct {
		Outstanding []struct {
			ID     *json.RawMessage `json:"id"`
			Method string           `json:"method"`
			Params json.RawMessage  `json:"params"`
		} `json:"outstanding"`
	}
	if err := json.Unmarshal(frame.Params, &params); err != nil {
		log.Printf("claude bridge serverRequest/replay 解析失败 err=%v", err)
		return nil
	}
	for _, entry := range params.Outstanding {
		if entry.ID == nil || strings.TrimSpace(entry.Method) == "" {
			continue
		}
		if !appServerServerRequestAllowed(p.runtimeID, entry.Method) {
			// The client cannot render it, so it will never answer it; leaving
			// it unregistered keeps the pending table honest.
			continue
		}
		if p.enforcesInboundThreadAuthorization() && !p.inboundServerRequestAllowed(entry.Params) {
			continue
		}
		if err := p.rememberPendingServerRequest(entry.ID, entry.Method, entry.Params); err != nil {
			if errors.Is(err, errGatewayAmbiguousRPC) {
				return err
			}
			log.Printf("claude bridge 重放 server request 登记失败 method=%s err=%v",
				sanitizeGatewayDiagnostic(entry.Method), err)
		}
	}
	return nil
}

func (p *appServerGatewayPolicy) rememberPendingServerRequest(id *json.RawMessage, method string, rawParams json.RawMessage) error {
	return p.rememberPendingServerRequestWithClaim(id, method, rawParams, "")
}

func (p *appServerGatewayPolicy) rememberPendingServerRequestWithClaim(id *json.RawMessage, method string, rawParams json.RawMessage, claimKey string) error {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return fmt.Errorf("app-server request 缺少 id")
	}
	threadID, turnID, itemID := appServerGatewayServerRequestScope(rawParams)
	identity, independent := serverRequestIdentity(method, rawParams)
	var requestedPermissions map[string]any
	if isPermissionsApprovalMethod(method) {
		params, err := decodeGatewayParams(rawParams)
		if err == nil {
			if raw, ok := params["permissions"].(map[string]any); ok {
				requestedPermissions, _ = sanitizedGatewayPermissionProfile(raw)
			}
		}
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	p.prunePendingServerRequestsLocked(now)
	if p.pendingServerRequests == nil {
		p.pendingServerRequests = map[string]appServerGatewayPendingServerRequest{}
	}
	// JSON-RPC replies carry no owner. A second outstanding identity with
	// the same typed ID must never replace the first request's authority.
	if old, exists := p.pendingServerRequests[key]; exists {
		if old.method != method || old.identity != identity {
			delete(p.pendingServerRequests, key)
			return errGatewayAmbiguousRPC
		}
		return nil
	} else if len(p.pendingServerRequests) >= appServerGatewayPendingServerRequestMax {
		return fmt.Errorf("gateway pending server request 过多")
	}
	delete(p.submittedOwners, key)
	p.pendingServerRequests[key] = appServerGatewayPendingServerRequest{
		identity: identity, independent: independent && turnID == "",
		method:               method,
		threadID:             threadID,
		turnID:               turnID,
		itemID:               itemID,
		requestedPermissions: requestedPermissions,
		dynamicToolClaimKey:  claimKey,
		createdAt:            now,
	}
	return nil
}

func appServerGatewayServerRequestScope(rawParams json.RawMessage) (string, string, string) {
	params, err := decodeGatewayParams(rawParams)
	if err != nil {
		return "", "", ""
	}
	threadID := ""
	for _, key := range []string{"threadId", "thread_id", "sessionId", "session_id", "conversationId", "conversation_id"} {
		if threadID, _ = gatewayStringParam(params, key); threadID != "" {
			break
		}
	}
	if threadID == "" {
		if thread, ok := params["thread"].(map[string]any); ok {
			for _, key := range []string{"id", "threadId", "thread_id", "sessionId", "session_id"} {
				if threadID, _ = gatewayStringParam(thread, key); threadID != "" {
					break
				}
			}
		}
	}
	turnID, _ := gatewayStringParam(params, "turnId")
	if turnID == "" {
		turnID, _ = gatewayStringParam(params, "turn_id")
	}
	if turnID == "" {
		if turn, ok := params["turn"].(map[string]any); ok {
			turnID, _ = gatewayStringParam(turn, "id")
		}
	}
	itemID, _ := gatewayStringParam(params, "itemId")
	if itemID == "" {
		itemID, _ = gatewayStringParam(params, "item_id")
	}
	if itemID == "" {
		for _, key := range []string{"requestId", "request_id", "approvalId", "approval_id", "callId", "call_id"} {
			if itemID, _ = gatewayStringParam(params, key); itemID != "" {
				break
			}
		}
	}
	return threadID, turnID, itemID
}

func (p *appServerGatewayPolicy) clearPendingServerRequestsForNotification(frame *appServerGatewayFrame) {
	method := strings.TrimSpace(frame.Method)
	switch method {
	case "serverRequest/resolved":
		threadID, _, itemID := appServerGatewayServerRequestScope(frame.Params)
		keys := gatewayResolutionRequestKeys(frame.Params)
		p.mu.Lock()
		defer p.mu.Unlock()
		if len(keys) > 0 {
			key := keys[0]
			if owner, ok := p.submittedOwners[key]; ok && (threadID == "" || owner.threadID == threadID) {
				delete(p.submittedOwners, key)
			}
			if pending, ok := p.pendingServerRequests[key]; ok && (threadID == "" || pending.threadID == threadID) {
				delete(p.pendingServerRequests, key)
			}
			return
		}
		if threadID == "" || itemID == "" {
			return
		}
		var match string
		for id, pending := range p.pendingServerRequests {
			if pending.threadID == threadID && pending.itemID == itemID {
				if match != "" {
					return
				}
				match = id
			}
		}
		if match != "" {
			delete(p.pendingServerRequests, match)
		}
	case "turn/completed", "thread/closed", "error":
		if gatewayErrorWillRetry(frame) {
			return
		}
		threadID, turnID, _ := appServerGatewayServerRequestScope(frame.Params)
		if threadID == "" {
			return
		}
		p.mu.Lock()
		for id, pending := range p.pendingServerRequests {
			if pending.threadID != threadID {
				continue
			}
			if method != "thread/closed" && turnID != "" && (pending.independent || pending.turnID != "" && pending.turnID != turnID) {
				continue
			}
			delete(p.pendingServerRequests, id)
		}
		p.mu.Unlock()
	}
}

func rawMessagePointer(value json.RawMessage) *json.RawMessage {
	if len(value) == 0 || string(value) == "null" {
		return nil
	}
	return &value
}

func (p *appServerGatewayPolicy) consumePendingServerRequest(id *json.RawMessage) (appServerGatewayPendingServerRequest, bool) {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return appServerGatewayPendingServerRequest{}, false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.prunePendingServerRequestsLocked(time.Now())
	request, ok := p.pendingServerRequests[key]
	if ok {
		delete(p.pendingServerRequests, key)
	}
	return request, ok
}

func (p *appServerGatewayPolicy) restorePendingServerRequest(
	id *json.RawMessage,
	request appServerGatewayPendingServerRequest,
) {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	if p.pendingServerRequests == nil {
		p.pendingServerRequests = map[string]appServerGatewayPendingServerRequest{}
	}
	if _, exists := p.pendingServerRequests[key]; !exists {
		delete(p.submittedOwners, key)
		p.pendingServerRequests[key] = request
	}
}

func (p *appServerGatewayPolicy) pendingServerRequest(id *json.RawMessage) (appServerGatewayPendingServerRequest, bool) {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return appServerGatewayPendingServerRequest{}, false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.prunePendingServerRequestsLocked(time.Now())
	request, ok := p.pendingServerRequests[key]
	return request, ok
}

// threadRouteFacts 是通知定位记录需要的线程事实快照。
//
// 它只读本连接与全局授权缓存，绝不在这里重新解析作用域：通知路径可能在
// broker 锁内被调用，而 gatewayScopeForPath 要拿 managed worktree 清理锁、还
// 可能改写注册表。projectID 优先取作用域 id —— iOS 用 /api/workspaces/resolve
// 的 ws_… 标识 worktree 与子目录会话，退回根项目 id 会让它认不出这条路由。
type threadRouteFacts struct {
	subagent  bool
	runtime   string
	cwd       string
	scopeID   string
	readOnly  bool
	projectID string
}

func (p *appServerGatewayPolicy) threadRouteFacts(threadID string) threadRouteFacts {
	if p == nil || p.router == nil || strings.TrimSpace(threadID) == "" {
		return threadRouteFacts{}
	}
	thread, ok := p.allowedThread(threadID)
	if !ok {
		return threadRouteFacts{}
	}
	facts := threadRouteFacts{
		subagent: thread.readOnlySubagent,
		runtime:  normalizeAppServerRuntimeID(thread.runtimeID),
		cwd:      thread.cwd,
		scopeID:  thread.scopeID,
		readOnly: thread.readOnly,
	}
	if facts.runtime == "" {
		facts.runtime = normalizeAppServerRuntimeID(p.runtimeID)
	}
	facts.projectID = facts.scopeID
	if facts.projectID == "" {
		if project, ok := p.router.projectForGatewayPath(thread.cwd); ok {
			facts.projectID = project.ID
		}
	}
	return facts
}

func (p *appServerGatewayPolicy) prunePendingServerRequestsLocked(now time.Time) {
	for key, owner := range p.submittedOwners {
		if !now.Before(owner.until) {
			delete(p.submittedOwners, key)
		}
	}
	for id, pending := range p.pendingServerRequests {
		if pending.createdAt.IsZero() || now.Sub(pending.createdAt) > appServerGatewayPendingServerRequestTTL {
			delete(p.pendingServerRequests, id)
		}
	}
}

func (p *appServerGatewayPolicy) hasPendingThreadResponses() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.prunePendingThreadsLocked(time.Now())
	return len(p.pendingThreads) > 0
}

func (p *appServerGatewayPolicy) forgetPending(id *json.RawMessage) {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return
	}
	p.mu.Lock()
	pending, ok := p.pendingThreads[key]
	if ok {
		delete(p.pendingThreads, key)
	}
	p.mu.Unlock()
	if ok {
		p.router.releaseManagedWorktreePendingUse(pending.managedWorktreePath)
	}
}

func (p *appServerGatewayPolicy) isClosed() bool {
	p.mu.Lock()
	closed := p.closed
	p.mu.Unlock()
	return closed
}

func (p *appServerGatewayPolicy) close() {
	p.closeCodexExternalWatcher()
	p.retireHistory()
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return
	}
	p.closed = true
	paths := make([]string, 0, len(p.pendingThreads))
	for key, pending := range p.pendingThreads {
		if pending.managedWorktreePath != "" {
			paths = append(paths, pending.managedWorktreePath)
		}
		delete(p.pendingThreads, key)
	}
	p.mu.Unlock()
	for _, path := range paths {
		p.router.releaseManagedWorktreePendingUse(path)
	}
	if p.router != nil {
		p.router.abandonMimiTaskDynamicClaims(p)
	}
}

func (p *appServerGatewayPolicy) threadsFromResult(raw json.RawMessage, pending appServerGatewayPendingThreadRequest) []appServerGatewayAllowedThread {
	type parsedThreadWire struct {
		wire   appServerGatewayThreadWire
		fields map[string]json.RawMessage
	}
	var threads []parsedThreadWire
	appendRawThread := func(value json.RawMessage) {
		trimmed := bytes.TrimSpace(value)
		if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
			return
		}
		var thread appServerGatewayThreadWire
		if json.Unmarshal(trimmed, &thread) != nil {
			return
		}
		var fields map[string]json.RawMessage
		_ = json.Unmarshal(trimmed, &fields)
		threads = append(threads, parsedThreadWire{wire: thread, fields: fields})
	}
	var object map[string]json.RawMessage
	if err := json.Unmarshal(raw, &object); err == nil {
		appendRawThread(object["thread"])
		for _, key := range []string{"data", "threads"} {
			if value := object[key]; len(value) > 0 {
				var list []json.RawMessage
				if err := json.Unmarshal(value, &list); err == nil {
					for _, rawItem := range list {
						appendRawThread(rawItem)
					}
				}
			}
		}
	}
	if len(threads) == 0 {
		var list []json.RawMessage
		if err := json.Unmarshal(raw, &list); err == nil {
			for _, rawItem := range list {
				appendRawThread(rawItem)
			}
		}
	}

	out := make([]appServerGatewayAllowedThread, 0, len(threads))
	var sameRepository *gatewaySameRepository
	defer func() { sameRepository.close() }()
	for _, parsed := range threads {
		item := parsed.wire
		id := firstNonEmpty(item.ID, item.ThreadID, item.SessionID)
		if strings.TrimSpace(id) == "" {
			continue
		}
		cwd := firstNonEmpty(item.CWD, item.Path, pending.cwd)
		scope, ok := p.router.gatewayScopeForPath(cwd)
		if !ok && (pending.method == "thread/list" || pending.method == "thread/read") {
			scope, ok = p.router.gatewayReadOnlyScopeForHistoryPath(cwd)
		}
		if !ok {
			continue
		}
		isSubagent := strings.TrimSpace(item.ParentThreadID) != ""
		readOnlyBrowseScope := false
		if pending.scopeID != "" && scope.id != pending.scopeID {
			// 按仓库列出的同仓 worktree 会话按自己的作用域授权，其他一律不登记。
			if pending.method != "thread/list" {
				continue
			}
			if scope.missing {
				pendingScope, pendingOK := p.router.gatewayReadOnlyScopeForHistoryPath(pending.cwd)
				if !pendingOK || !realPathWithin(pendingScope.realPath, scope.realPath) {
					continue
				}
			} else {
				if sameRepository == nil {
					sameRepository = newGatewaySameRepository(pending.cwd)
				}
				if !sameRepository.matches(scope.realPath) {
					continue
				}
			}
			// 与全局发现一致：只在 browse_roots 内可见或目录已缺失的会话只读。
			readOnlyBrowseScope = scope.browse
		}
		built := buildAllowedThreadFromWire(
			strings.TrimSpace(id),
			normalizeAppServerRuntimeID(p.runtimeID),
			scope.realPath,
			scope.id,
			parsed.fields,
			item,
			isSubagent,
			readOnlyBrowseScope,
			scope.missing,
			pending.method == "thread/start" && autoThreadTitleRuntimeSupported(p.runtimeID),
		)
		if pending.method == "thread/read" || pending.method == "thread/start" || pending.method == "thread/fork" {
			built.clearPushSeeded = true
		}
		out = append(out, built)
		out = append(out, relatedThreadsForParent(
			receiverThreadIDsFromWireTurns(item.Turns, built.id),
			built.id,
			normalizeAppServerRuntimeID(p.runtimeID),
			scope.realPath,
			scope.id,
		)...)
	}
	if pending.threadID != "" {
		out = append(out, p.relatedThreadsFromResult(raw, pending)...)
	}
	return out
}

func (p *appServerGatewayPolicy) relatedThreadsFromResult(
	raw json.RawMessage,
	pending appServerGatewayPendingThreadRequest,
) []appServerGatewayAllowedThread {
	parent, ok := p.allowedThread(pending.threadID)
	if !ok {
		return nil
	}
	var ids []string
	if pending.method == "thread/items/list" {
		ids = receiverThreadIDsFromItemEntries(raw, pending.itemsTurnID, pending.threadID)
	} else {
		ids = receiverThreadIDsFromJSON(raw, pending.threadID)
	}
	return relatedThreadsForParent(
		ids,
		pending.threadID,
		normalizeAppServerRuntimeID(p.runtimeID),
		parent.cwd,
		parent.scopeID,
	)
}

// mergeGatewayAllowedThread 保留兼容入口，委托给带正交限制位与版本仲裁的统一合并函数。
func mergeGatewayAllowedThread(existing, incoming appServerGatewayAllowedThread) appServerGatewayAllowedThread {
	return mergeGatewayAllowedThreadWithVersion(existing, true, !existing.pushSeededOnly, incoming, nil)
}

func (p *appServerGatewayPolicy) normalizeAllowedThread(thread appServerGatewayAllowedThread) (appServerGatewayAllowedThread, bool) {
	if strings.TrimSpace(thread.id) == "" || strings.TrimSpace(thread.scopeID) == "" {
		return appServerGatewayAllowedThread{}, false
	}
	if existing, ok := p.allowedThread(thread.id); ok {
		thread = mergeGatewayAllowedThreadWithVersion(existing, true, !existing.pushSeededOnly, thread, nil)
	} else {
		thread = mergeGatewayAllowedThreadWithVersion(appServerGatewayAllowedThread{}, false, false, thread, nil)
	}
	if strings.TrimSpace(thread.runtimeID) == "" {
		thread.runtimeID = normalizeAppServerRuntimeID(p.runtimeID)
	}
	thread.lastSeen = p.now()
	return thread, true
}

func (p *appServerGatewayPolicy) commitAllowedThreadsLocked(threads []appServerGatewayAllowedThread, now time.Time) {
	if len(threads) == 0 {
		return
	}
	if p.router == nil {
		for _, incoming := range threads {
			if strings.TrimSpace(incoming.id) == "" || strings.TrimSpace(incoming.scopeID) == "" {
				continue
			}
			if strings.TrimSpace(incoming.runtimeID) == "" {
				incoming.runtimeID = normalizeAppServerRuntimeID(p.runtimeID)
			}
			existing, ok := p.allowedThreads[incoming.id]
			merged := mergeGatewayAllowedThreadWithVersion(existing, ok, ok && !existing.pushSeededOnly, incoming, nil)
			merged.lastSeen = now
			p.allowedThreads[merged.id] = merged
		}
		return
	}
	p.router.gatewayThreadsMu.Lock()
	defer p.router.gatewayThreadsMu.Unlock()
	p.syncRestrictionEvictionEpochLocked(now)
	allocVersion := func() uint64 {
		p.router.nextGatewayThreadDirectInputVersion++
		return p.router.nextGatewayThreadDirectInputVersion
	}
	for _, incoming := range threads {
		if strings.TrimSpace(incoming.id) == "" || strings.TrimSpace(incoming.scopeID) == "" {
			continue
		}
		if strings.TrimSpace(incoming.runtimeID) == "" {
			incoming.runtimeID = normalizeAppServerRuntimeID(p.runtimeID)
		}
		incoming.runtimeID = normalizeAppServerRuntimeID(incoming.runtimeID)
		key := gatewayThreadCacheKey(incoming.runtimeID, incoming.id)
		connOld, hasConn := p.allowedThreads[incoming.id]
		globalOld, hasMain, hasAnyGlobal := p.router.effectiveGatewayThreadLocked(key, now)
		historical, hasHist := mergeHistoricalBaseline(connOld, hasConn, globalOld, hasAnyGlobal, hasMain)
		hasLive := (hasConn && !connOld.pushSeededOnly) || (hasMain && !globalOld.pushSeededOnly)
		merged := mergeGatewayAllowedThreadWithVersion(historical, hasHist, hasLive, incoming, allocVersion)
		merged.lastSeen = now
		p.allowedThreads[merged.id] = merged

		globalEntry := merged
		globalEntry.autoTitleEligible = false
		p.router.gatewayThreads[key] = globalEntry
		p.router.recordGatewayThreadRestrictionLocked(key, globalEntry, now)
		p.router.gatewayThreadsMutationEpoch++
	}
	p.router.pruneGatewayThreadsLocked(now)
}

func (p *appServerGatewayPolicy) allowThread(thread appServerGatewayAllowedThread) {
	if strings.TrimSpace(thread.id) == "" || strings.TrimSpace(thread.scopeID) == "" {
		return
	}
	p.mu.Lock()
	p.commitAllowedThreadsLocked([]appServerGatewayAllowedThread{thread}, p.now())
	p.mu.Unlock()
}

func (p *appServerGatewayPolicy) completePendingThreadResponse(key string, pending appServerGatewayPendingThreadRequest, threads []appServerGatewayAllowedThread) bool {
	if pending.managedWorktreePath == "" {
		p.mu.Lock()
		now := p.now()
		p.prunePendingThreadsLocked(now)
		current, ok := p.pendingThreads[key]
		if p.closed || !ok || current.createdAt != pending.createdAt || current.pendingSeq != pending.pendingSeq || current.expired {
			if ok && current.createdAt == pending.createdAt && current.pendingSeq == pending.pendingSeq && current.expired {
				delete(p.pendingThreads, key)
			}
			p.mu.Unlock()
			return false
		}
		delete(p.pendingThreads, key)
		p.commitAllowedThreadsLocked(threads, now)
		p.mu.Unlock()
		return true
	}

	// 固定锁顺序 cleanupMu -> policy.mu -> gatewayThreadsMu。policy.mu 与
	// pending entry 一起充当 close barrier：close 若先发生，晚到响应
	// 不得重新登记 thread；响应若先发生，则在同一 cleanup
	// 临界区内完成全局授权与 lease 释放。
	p.router.managedWorktreeCleanupMu.Lock()
	p.mu.Lock()
	now := p.now()
	current, ok := p.pendingThreads[key]
	if p.closed || !ok || current.managedWorktreePath != pending.managedWorktreePath || current.createdAt != pending.createdAt || current.pendingSeq != pending.pendingSeq {
		p.mu.Unlock()
		p.router.managedWorktreeCleanupMu.Unlock()
		return false
	}
	if p.beforeManagedComplete != nil {
		p.beforeManagedComplete()
	}
	delete(p.pendingThreads, key)
	p.commitAllowedThreadsLocked(threads, now)
	p.router.releaseManagedWorktreePendingUseLocked(pending.managedWorktreePath)
	p.mu.Unlock()
	p.router.managedWorktreeCleanupMu.Unlock()
	return true
}

func (r *Router) allowGatewayThread(thread appServerGatewayAllowedThread) {
	if r == nil || strings.TrimSpace(thread.id) == "" || strings.TrimSpace(thread.scopeID) == "" {
		return
	}
	if strings.TrimSpace(thread.runtimeID) == "" {
		thread.runtimeID = "codex"
	}
	thread.runtimeID = normalizeAppServerRuntimeID(thread.runtimeID)
	// 新建资格只属于发起 thread/start 的 gateway 连接。全局表服务断线恢复，
	// 不能让一次 resume 在重连后把历史线程误判成新会话。
	thread.autoTitleEligible = false
	now := time.Now()
	key := gatewayThreadCacheKey(thread.runtimeID, thread.id)
	r.gatewayThreadsMu.Lock()
	globalOld, hasMain, hasAnyGlobal := r.effectiveGatewayThreadLocked(key, now)
	hasLive := hasMain && !globalOld.pushSeededOnly
	allocVersion := func() uint64 {
		r.nextGatewayThreadDirectInputVersion++
		return r.nextGatewayThreadDirectInputVersion
	}
	merged := mergeGatewayAllowedThreadWithVersion(globalOld, hasAnyGlobal, hasLive, thread, allocVersion)
	merged.lastSeen = now
	merged.autoTitleEligible = false
	r.gatewayThreads[key] = merged
	r.recordGatewayThreadRestrictionLocked(key, merged, now)
	r.gatewayThreadsMutationEpoch++
	r.pruneGatewayThreadsLocked(now)
	r.gatewayThreadsMu.Unlock()
}

func gatewayThreadCacheKey(runtimeID string, threadID string) string {
	return normalizeAppServerRuntimeID(runtimeID) + "\x00" + strings.TrimSpace(threadID)
}

func (r *Router) pruneGatewayThreadsLocked(now time.Time) {
	for id, thread := range r.gatewayThreads {
		if gatewayThreadCacheExpired(thread, now) {
			delete(r.gatewayThreads, id)
		}
	}
	for len(r.gatewayThreads) > appServerGatewayThreadCacheMax {
		oldestID := ""
		oldestSeen := time.Time{}
		for id, thread := range r.gatewayThreads {
			seen := thread.lastSeen
			if seen.IsZero() {
				seen = now.Add(-appServerGatewayThreadCacheTTL - time.Nanosecond)
			}
			if oldestID == "" || seen.Before(oldestSeen) {
				oldestID = id
				oldestSeen = seen
			}
		}
		if oldestID == "" {
			return
		}
		delete(r.gatewayThreads, oldestID)
	}
}

func gatewayThreadCacheExpired(thread appServerGatewayAllowedThread, now time.Time) bool {
	if thread.lastSeen.IsZero() {
		return false
	}
	return now.Sub(thread.lastSeen) > appServerGatewayThreadCacheTTL
}

func gatewayRequestIDKey(id *json.RawMessage) string {
	if id == nil || len(bytes.TrimSpace(*id)) == 0 {
		return ""
	}
	return string(bytes.TrimSpace(*id))
}

func decodeGatewayParams(raw json.RawMessage) (map[string]any, error) {
	if len(bytes.TrimSpace(raw)) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return map[string]any{}, nil
	}
	var params map[string]any
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	// 官方 app-server 当前使用命名参数；远程 gateway 不支持 positional params，避免校验策略时漏掉 cwd/sandbox 字段。
	if err := decoder.Decode(&params); err != nil {
		return nil, fmt.Errorf("JSON-RPC params 必须是对象")
	}
	return params, nil
}
