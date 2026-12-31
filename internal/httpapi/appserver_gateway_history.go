package httpapi

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"
)

func (p *appServerGatewayPolicy) reserveHistoryRequest(id *json.RawMessage, method string, params map[string]any, requestBytes int) *appServerGatewayPolicyError {
	key := gatewayRequestIDKey(id)
	var search *agyGlobalListSearch
	agySearch := method == "thread/list" && agyThreadListUsesSearchTransaction(p.runtimeID, params)
	if agySearch {
		p.mu.Lock()
		search = p.pendingThreads[key].agySearch
		p.mu.Unlock()
	}
	var cwd string
	if method == "thread/list" {
		cwd = gatewayOptionalStringParam(params, "cwd")
		var dirs []string
		if search != nil {
			dirs = search.dirs
		}
		params = gatewayThreadListHistoryParams(p.runtimeID, params, dirs)
	}
	pending, ok := gatewayHistoryRequestFromParams(method, params)
	if !ok {
		return nil
	}
	if key == "" {
		return &appServerGatewayPolicyError{id: id, message: fmt.Sprintf("%s 请求缺少 id", method)}
	}
	// 保留原有列表预算桶，规范目录只影响查询身份。
	pending.cwd = cwd
	pending.artifactSinkGen = p.activeSinkGen()
	pending.fingerprint = gatewayHistoryRequestFingerprint(p.runtimeID, pending)
	pending.inflightOwner = p.historyInflightOwnerPrefix() + key
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.historyRetired {
		return &appServerGatewayPolicyError{id: id, message: "app-server gateway 连接已关闭"}
	}
	now := time.Now()
	p.pruneHistoryLocked(now)
	samePageRetry := false
	if agySearch {
		thread := p.pendingThreads[key]
		if p.agySearchStopped || search == nil || thread.agySearch != search {
			return &appServerGatewayPolicyError{id: id, message: "app-server gateway 连接已关闭"}
		}
		// RPC id 可复用，旧请求解锁后释放指纹时必须校验登记代次。
		pending.inflightOwner = fmt.Sprintf("%s\x00%d", pending.inflightOwner, thread.pendingSeq)
		samePageRetry = thread.agySearch.samePageRetry
	}
	if !p.reserveHistoryInflight(pending) {
		return &appServerGatewayPolicyError{
			id:      id,
			message: fmt.Sprintf("%s 相同历史或列表请求仍在执行，请稍后重试", method),
			data: gatewayPolicyErrorData("history_request_in_flight", time.Second, map[string]any{
				"method": method,
			}),
		}
	}
	budgetKey := gatewayHistoryBudgetKey(gatewayHistoryBudgetSubject(pending), pending.method, pending.itemsView)

	if p.pendingHistory == nil {
		p.pendingHistory = map[string]appServerGatewayPendingHistoryRequest{}
	}
	if pending.redactOnly {
		// 追踪表满时放弃改写而不是拒绝请求：redact-only 请求宁可原样透传也不能失败。
		if _, exists := p.pendingHistory[key]; !exists && len(p.pendingHistory) >= appServerGatewayPendingHistoryRequestMax {
			p.releaseHistoryInflight(pending)
			return nil
		}
		pending.createdAt = now
		p.pendingHistory[key] = pending
		return nil
	}
	if policyErr := p.router.reserveHistoryGlobalBudget(id, pending); policyErr != nil {
		p.releaseHistoryInflight(pending)
		p.recordHistoryRateLimited(pending.method)
		return policyErr
	}
	if _, exists := p.pendingHistory[key]; !exists && len(p.pendingHistory) >= appServerGatewayPendingHistoryRequestMax {
		p.releaseHistoryInflight(pending)
		return &appServerGatewayPolicyError{id: id, message: "gateway pending history 请求过多"}
	}
	if p.historyBudgets == nil {
		p.historyBudgets = map[string]appServerGatewayHistoryBudget{}
	}
	continuationKey, continuation := p.historyContinuationLocked(pending, now)
	continuation = continuation && !samePageRetry
	aggregateKey, aggregateBudget, aggregateErr := p.checkHistoryItemsAggregateBudgetLocked(
		id,
		pending,
		now,
		requestBytes,
		continuation,
	)
	if aggregateErr != nil {
		p.releaseHistoryInflight(pending)
		p.recordHistoryRateLimited(pending.method)
		return aggregateErr
	}
	budget := p.historyBudgets[budgetKey]
	if budget.windowStarted.IsZero() || now.Sub(budget.windowStarted) >= appServerGatewayHistoryBudgetWindow {
		budget = appServerGatewayHistoryBudget{windowStarted: now}
	}
	if budget.blockedUntil.After(now) {
		p.historyBudgets[budgetKey] = budget
		p.releaseHistoryInflight(pending)
		p.recordHistoryRateLimited(pending.method)
		return gatewayHistoryBudgetPolicyError(
			id,
			fmt.Sprintf("%s 同一 thread/method 正在临时限流，请稍后重试或降低 limit/itemsView（itemsView=%s）", method, pending.itemsView),
			"history_budget_limited",
			budget.blockedUntil.Sub(now),
			pending,
			nil,
		)
	}
	if !continuation && appServerGatewayHistoryBudgetMaxRequests > 0 && budget.requests >= appServerGatewayHistoryBudgetMaxRequests {
		budget.blockedUntil = now.Add(appServerGatewayHistoryBudgetWindow)
		p.historyBudgets[budgetKey] = budget
		p.releaseHistoryInflight(pending)
		p.recordHistoryRateLimited(pending.method)
		return gatewayHistoryBudgetPolicyError(
			id,
			fmt.Sprintf("%s 同一 thread/method 请求过于频繁，请稍后重试（itemsView=%s）", method, pending.itemsView),
			"history_budget_limited",
			appServerGatewayHistoryBudgetWindow,
			pending,
			nil,
		)
	}
	if appServerGatewayHistoryBudgetMaxRequestBytes > 0 && budget.requestBytes+int64(requestBytes) > appServerGatewayHistoryBudgetMaxRequestBytes {
		budget.blockedUntil = now.Add(appServerGatewayHistoryBudgetWindow)
		p.historyBudgets[budgetKey] = budget
		p.releaseHistoryInflight(pending)
		p.recordHistoryRateLimited(pending.method)
		return gatewayHistoryBudgetPolicyError(
			id,
			fmt.Sprintf("%s 同一 thread/method 请求字节预算已用尽，请稍后重试（itemsView=%s）", method, pending.itemsView),
			"history_budget_limited",
			appServerGatewayHistoryBudgetWindow,
			pending,
			nil,
		)
	}
	if appServerGatewayHistoryBudgetMaxResponseBytes > 0 && budget.responseBytes >= appServerGatewayHistoryBudgetMaxResponseBytes {
		budget.blockedUntil = now.Add(appServerGatewayHistoryBudgetWindow)
		p.historyBudgets[budgetKey] = budget
		p.releaseHistoryInflight(pending)
		p.recordHistoryRateLimited(pending.method)
		return gatewayHistoryBudgetPolicyError(
			id,
			fmt.Sprintf("%s 同一 thread/method 历史响应预算已用尽，请稍后重试（itemsView=%s）", method, pending.itemsView),
			"history_budget_limited",
			appServerGatewayHistoryBudgetWindow,
			pending,
			nil,
		)
	}
	if !continuation {
		budget.requests++
	}
	budget.requestBytes += int64(requestBytes)
	p.historyBudgets[budgetKey] = budget
	if aggregateKey != "" {
		if !continuation {
			aggregateBudget.requests++
		}
		aggregateBudget.requestBytes += int64(requestBytes)
		p.historyBudgets[aggregateKey] = aggregateBudget
	}
	if continuation {
		delete(p.historyContinuations, continuationKey)
	}
	pending.createdAt = now
	p.pendingHistory[key] = pending
	return nil
}

func (p *appServerGatewayPolicy) checkHistoryItemsAggregateBudgetLocked(
	id *json.RawMessage,
	request appServerGatewayPendingHistoryRequest,
	now time.Time,
	requestBytes int,
	continuation bool,
) (string, appServerGatewayHistoryBudget, *appServerGatewayPolicyError) {
	if request.method != "thread/items/list" {
		return "", appServerGatewayHistoryBudget{}, nil
	}
	key := gatewayHistoryBudgetKey(strings.TrimSpace(request.threadID), request.method, "itemsAggregate")
	budget := p.historyBudgets[key]
	if budget.windowStarted.IsZero() || now.Sub(budget.windowStarted) >= appServerGatewayHistoryBudgetWindow {
		budget = appServerGatewayHistoryBudget{windowStarted: now}
	}
	extra := map[string]any{"scope": "thread", "budget": "items_aggregate"}
	if budget.blockedUntil.After(now) {
		p.historyBudgets[key] = budget
		return "", budget, gatewayHistoryBudgetPolicyError(
			id,
			"thread/items/list 同一 thread 正在临时限流，请稍后重试",
			"history_budget_limited",
			budget.blockedUntil.Sub(now),
			request,
			extra,
		)
	}
	if !continuation && appServerGatewayHistoryItemsAggregateMaxRequests > 0 &&
		budget.requests >= appServerGatewayHistoryItemsAggregateMaxRequests {
		budget.blockedUntil = now.Add(appServerGatewayHistoryBudgetWindow)
		p.historyBudgets[key] = budget
		return "", budget, gatewayHistoryBudgetPolicyError(
			id,
			"thread/items/list 同一 thread 请求过于频繁，请稍后重试",
			"history_budget_limited",
			appServerGatewayHistoryBudgetWindow,
			request,
			extra,
		)
	}
	if appServerGatewayHistoryItemsAggregateMaxRequestBytes > 0 &&
		budget.requestBytes+int64(requestBytes) > appServerGatewayHistoryItemsAggregateMaxRequestBytes {
		budget.blockedUntil = now.Add(appServerGatewayHistoryBudgetWindow)
		p.historyBudgets[key] = budget
		return "", budget, gatewayHistoryBudgetPolicyError(
			id,
			"thread/items/list 同一 thread 请求字节预算已用尽，请稍后重试",
			"history_budget_limited",
			appServerGatewayHistoryBudgetWindow,
			request,
			extra,
		)
	}
	return key, budget, nil
}

func gatewayHistoryRequestFromParams(method string, params map[string]any) (appServerGatewayPendingHistoryRequest, bool) {
	switch method {
	case "thread/list":
		cwd, _ := gatewayStringParam(params, "cwd")
		query := gatewayThreadListQueryFingerprint(params)
		return appServerGatewayPendingHistoryRequest{
			method: method, cwd: cwd, cursor: gatewayOptionalStringParam(params, "cursor"),
			limit: gatewayOptionalInt64Param(params, "limit"), sortKey: gatewayOptionalStringParam(params, "sortKey"),
			sortDirection:     gatewayOptionalStringParam(params, "sortDirection"),
			itemsView:         "list",
			useStateDBOnly:    gatewayOptionalBoolFingerprintParam(params, "useStateDbOnly"),
			refreshHistory:    gatewayOptionalBoolFingerprintParam(params, "refreshHistory"),
			continuationQuery: query, filterFingerprint: query,
		}, true
	case "thread/search":
		// 搜索没有 cwd/threadId，请求指纹必须包含完整的安全参数；预算 subject 则使用固定
		// search 桶，避免把用户搜索词写入诊断信息或错误响应。
		safeParams := sanitizedGatewayThreadSearchParams(params)
		filterFingerprint, _ := json.Marshal(safeParams)
		return appServerGatewayPendingHistoryRequest{
			method: method, cursor: gatewayOptionalStringParam(safeParams, "cursor"),
			limit: gatewayOptionalInt64Param(safeParams, "limit"), sortDirection: gatewayOptionalStringParam(safeParams, "sortDirection"),
			itemsView: "search", filterFingerprint: string(filterFingerprint),
		}, true
	case "thread/turns/list":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return appServerGatewayPendingHistoryRequest{}, false
		}
		limit := gatewayOptionalInt64Param(params, "limit")
		if limit == 0 {
			limit = appServerGatewayThreadTurnsDefaultLimit
		}
		if gatewayHistoryItemsViewFromParams(params) == "full" && limit > appServerGatewayThreadTurnsFullMaxLimit {
			limit = appServerGatewayThreadTurnsFullMaxLimit
		}
		return appServerGatewayPendingHistoryRequest{
			method: method, threadID: threadID, cursor: gatewayOptionalStringParam(params, "cursor"), limit: limit,
			sortDirection: gatewayOptionalStringParam(params, "sortDirection"), itemsView: gatewayHistoryItemsViewFromParams(params),
		}, true
	case "thread/items/list":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return appServerGatewayPendingHistoryRequest{}, false
		}
		return appServerGatewayPendingHistoryRequest{
			method: method, threadID: threadID, cursor: gatewayOptionalStringParam(params, "cursor"),
			limit: gatewayOptionalInt64Param(params, "limit"), sortDirection: gatewayOptionalStringParam(params, "sortDirection"),
			// filterFingerprint 是请求指纹的不透明维度。此处保留 turnId，
			// 避免同一 Thread 不同 Turn 的 items 分页被误判为重复请求。
			itemsView: "items", filterFingerprint: gatewayOptionalStringParam(params, "turnId"),
		}, true
	case "thread/read":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return appServerGatewayPendingHistoryRequest{}, false
		}
		includeTurns, includeTurnsOK := gatewayBoolParam(params, "includeTurns")
		if includeTurnsOK && includeTurns {
			return appServerGatewayPendingHistoryRequest{method: method, threadID: threadID, itemsView: "fullRead", includeTurns: true}, true
		}
	case "thread/resume":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return appServerGatewayPendingHistoryRequest{}, false
		}
		if page, pageOK := params["initialTurnsPage"].(map[string]any); pageOK {
			safePage := sanitizedGatewayInitialTurnsPage(page)
			return appServerGatewayPendingHistoryRequest{
				method: method, threadID: threadID,
				limit: gatewayOptionalInt64Param(safePage, "limit"), sortDirection: gatewayOptionalStringParam(safePage, "sortDirection"),
				itemsView: gatewayHistoryItemsViewFromParams(safePage),
			}, true
		}
		// resume 一次性带回整段 thread（大线程 9MB+ 内联图），必须做图片改写；
		// 但它是消息发送的前置绑定，不能被预算/cap 阻断。
		return appServerGatewayPendingHistoryRequest{method: method, threadID: threadID, itemsView: "resume", redactOnly: true}, true
	}
	return appServerGatewayPendingHistoryRequest{}, false
}

func gatewayHistoryRequestFingerprint(runtimeID string, request appServerGatewayPendingHistoryRequest) string {
	cwd := request.cwd
	if request.method == "thread/list" {
		// 列表作用域已纳入查询摘要，避免原始目录写法破坏去重。
		cwd = ""
	}
	// 指纹只由会改变上游结果的协议字段组成；JSON 编码避免 cwd/cursor 中的分隔符造成碰撞。
	encoded, _ := json.Marshal(struct {
		Runtime        string `json:"runtime"`
		Method         string `json:"method"`
		ThreadID       string `json:"thread,omitempty"`
		CWD            string `json:"cwd,omitempty"`
		Cursor         string `json:"cursor,omitempty"`
		Limit          int64  `json:"limit,omitempty"`
		SortKey        string `json:"sortKey,omitempty"`
		SortDirection  string `json:"sortDirection,omitempty"`
		ItemsView      string `json:"itemsView,omitempty"`
		UseStateDBOnly string `json:"useStateDbOnly,omitempty"`
		RefreshHistory string `json:"refreshHistory,omitempty"`
		Filter         string `json:"filter,omitempty"`
	}{
		Runtime: normalizeAppServerRuntimeID(runtimeID), Method: request.method, ThreadID: request.threadID,
		CWD: cwd, Cursor: request.cursor, Limit: request.limit, SortKey: request.sortKey, SortDirection: request.sortDirection,
		ItemsView: request.itemsView, UseStateDBOnly: request.useStateDBOnly,
		RefreshHistory: request.refreshHistory, Filter: request.filterFingerprint,
	})
	return string(encoded)
}

func gatewayOptionalStringParam(params map[string]any, key string) string {
	value, _ := gatewayStringParam(params, key)
	return strings.TrimSpace(value)
}

func gatewayOptionalInt64Param(params map[string]any, key string) int64 {
	value, ok := params[key]
	if !ok || value == nil {
		return 0
	}
	parsed, _ := gatewayJSONNumberInt64(value)
	return parsed
}

func gatewayOptionalBoolFingerprintParam(params map[string]any, key string) string {
	value, ok := params[key]
	if !ok || value == nil {
		return "unset"
	}
	if flag, ok := value.(bool); ok && flag {
		return "true"
	}
	return "false"
}

func (p *appServerGatewayPolicy) reserveHistoryInflight(request appServerGatewayPendingHistoryRequest) bool {
	if p == nil || p.router == nil || p.router.monitor == nil || request.fingerprint == "" {
		return true
	}
	return p.router.monitor.reserveHistoryInflight(request.fingerprint, request.inflightOwner, request.method, appServerGatewayPendingHistoryRequestTTL)
}

func (p *appServerGatewayPolicy) releaseHistoryInflight(request appServerGatewayPendingHistoryRequest) {
	if p == nil || p.router == nil || p.router.monitor == nil {
		return
	}
	p.router.monitor.releaseHistoryInflight(request.fingerprint, request.inflightOwner)
}

func (p *appServerGatewayPolicy) historyInflightOwnerPrefix() string {
	return fmt.Sprintf("%p\x00", p)
}

func (p *appServerGatewayPolicy) retireHistory() {
	p.retireHistoryOnce.Do(func() {
		p.mu.Lock()
		p.historyRetired = true
		p.mu.Unlock()

		// 回包可能已经从 pendingHistory 摘走请求，按 owner 清理才能释放这些登记。
		if p.router != nil {
			p.router.monitor.releaseHistoryInflightByOwnerPrefix(p.historyInflightOwnerPrefix())
		}
	})
}

func (p *appServerGatewayPolicy) recordHistoryRateLimited(method string) {
	if p == nil || p.router == nil || p.router.monitor == nil {
		return
	}
	p.router.monitor.recordHistoryRateLimited(method)
}

func (p *appServerGatewayPolicy) recordHistoryResponseMetrics(method string, responseBytes int, blocked bool) {
	if p == nil || p.router == nil || p.router.monitor == nil {
		return
	}
	p.router.monitor.recordHistoryResponseMetrics(method, responseBytes, blocked)
}

func gatewayHistoryItemsViewFromParams(params map[string]any) string {
	if itemsView, ok := gatewayStringParam(params, "itemsView"); ok {
		if normalized := strings.TrimSpace(itemsView); normalized != "" {
			return normalized
		}
	}
	return "full"
}

func gatewayHistoryBudgetKey(threadID string, method string, itemsView string) string {
	return strings.TrimSpace(threadID) + "\x00" + strings.TrimSpace(method) + "\x00" + strings.TrimSpace(itemsView)
}

func gatewayHistoryBudgetSubject(request appServerGatewayPendingHistoryRequest) string {
	if request.method == "thread/items/list" {
		// 首页会逐回合补齐 items。不同回合不能共用六次请求预算，否则十回合的
		// 小首页也必然等待 15 秒；全局响应字节预算仍限制跨回合的总下行量。
		// filterFingerprint 在 items 请求中保存 turnId；不包含 cursor，防止伪造换页绕过限制。
		// 上游签发的续页另由 historyContinuations 放行次数预算。
		encoded, _ := json.Marshal([]string{strings.TrimSpace(request.threadID), request.filterFingerprint})
		return string(encoded)
	}
	if threadID := strings.TrimSpace(request.threadID); threadID != "" {
		return threadID
	}
	if request.method == "thread/search" {
		return "thread-search"
	}
	if request.method == "thread/list" && strings.TrimSpace(request.cwd) == "" {
		return "thread-list-global"
	}
	return strings.TrimSpace(request.cwd)
}

func gatewayHistoryBudgetPolicyError(
	id *json.RawMessage,
	message string,
	reason string,
	retryAfter time.Duration,
	request appServerGatewayPendingHistoryRequest,
	extra map[string]any,
) *appServerGatewayPolicyError {
	data := gatewayPolicyErrorData(reason, retryAfter, extra)
	if strings.TrimSpace(request.method) != "" {
		data["method"] = request.method
	}
	if strings.TrimSpace(request.threadID) != "" {
		data["threadId"] = request.threadID
	}
	if strings.TrimSpace(request.cwd) != "" {
		data["cwd"] = request.cwd
	}
	if strings.TrimSpace(request.itemsView) != "" {
		data["itemsView"] = request.itemsView
	}
	return &appServerGatewayPolicyError{
		id:                    id,
		message:               message,
		data:                  data,
		historyBudgetRejected: true,
	}
}

func gatewayPolicyErrorData(reason string, retryAfter time.Duration, extra map[string]any) map[string]any {
	data := map[string]any{}
	if reason != "" {
		data["reason"] = reason
	}
	if retryAfter > 0 {
		retryAfterMs := int64((retryAfter + time.Millisecond - 1) / time.Millisecond)
		retryAfterSeconds := int64((retryAfter + time.Second - 1) / time.Second)
		if retryAfterMs < 1 {
			retryAfterMs = 1
		}
		if retryAfterSeconds < 1 {
			retryAfterSeconds = 1
		}
		data["retryAfterMs"] = retryAfterMs
		data["retryAfterSeconds"] = retryAfterSeconds
	}
	for key, value := range extra {
		data[key] = value
	}
	return data
}

func (p *appServerGatewayPolicy) pruneHistoryLocked(now time.Time) {
	for id, pending := range p.pendingHistory {
		if pending.createdAt.IsZero() || now.Sub(pending.createdAt) > appServerGatewayPendingHistoryRequestTTL {
			delete(p.pendingHistory, id)
			p.releaseHistoryInflight(pending)
		}
	}
	for key, budget := range p.historyBudgets {
		if budget.windowStarted.IsZero() || (now.Sub(budget.windowStarted) >= appServerGatewayHistoryBudgetWindow && !budget.blockedUntil.After(now)) {
			delete(p.historyBudgets, key)
		}
	}
	p.pruneHistoryContinuationsLocked(now)
}

func (p *appServerGatewayPolicy) consumePendingHistoryRequest(id *json.RawMessage) (appServerGatewayPendingHistoryRequest, bool) {
	key := gatewayRequestIDKey(id)
	if key == "" {
		return appServerGatewayPendingHistoryRequest{}, false
	}
	p.mu.Lock()
	p.pruneHistoryLocked(time.Now())
	request, ok := p.pendingHistory[key]
	if ok {
		delete(p.pendingHistory, key)
		p.releaseHistoryInflight(request)
	}
	p.mu.Unlock()
	return request, ok
}

func (p *appServerGatewayPolicy) cancelPendingHistoryRequest(id *json.RawMessage) {
	_, _ = p.consumePendingHistoryRequest(id)
}

func (p *appServerGatewayPolicy) recordHistoryResponseBudget(request appServerGatewayPendingHistoryRequest, responseBytes int) {
	subject := gatewayHistoryBudgetSubject(request)
	if subject == "" || strings.TrimSpace(request.method) == "" {
		return
	}
	now := p.now()
	p.mu.Lock()
	p.recordHistoryResponseBudgetLocked(request, responseBytes, now)
	p.mu.Unlock()

	p.router.recordHistoryGlobalResponseBudget(request, responseBytes)
}

// recordHistoryResponseBudgetLocked 要求调用方已持有 p.mu，只更新连接级下行预算。
func (p *appServerGatewayPolicy) recordHistoryResponseBudgetLocked(request appServerGatewayPendingHistoryRequest, responseBytes int, now time.Time) {
	subject := gatewayHistoryBudgetSubject(request)
	if subject == "" || strings.TrimSpace(request.method) == "" {
		return
	}
	key := gatewayHistoryBudgetKey(subject, request.method, request.itemsView)
	if p.historyBudgets == nil {
		p.historyBudgets = map[string]appServerGatewayHistoryBudget{}
	}
	budget := p.historyBudgets[key]
	if budget.windowStarted.IsZero() || now.Sub(budget.windowStarted) >= appServerGatewayHistoryBudgetWindow {
		budget = appServerGatewayHistoryBudget{windowStarted: now}
	}
	budget.responseBytes += int64(responseBytes)
	if appServerGatewayHistoryBudgetMaxResponseBytes > 0 && budget.responseBytes >= appServerGatewayHistoryBudgetMaxResponseBytes {
		budget.blockedUntil = now.Add(appServerGatewayHistoryBudgetWindow)
	}
	p.historyBudgets[key] = budget
}

func (r *Router) reserveHistoryGlobalBudget(id *json.RawMessage, request appServerGatewayPendingHistoryRequest) *appServerGatewayPolicyError {
	if r == nil || request.redactOnly || appServerGatewayHistoryGlobalMaxResponseBytes <= 0 {
		return nil
	}
	now := time.Now()
	window := appServerGatewayHistoryGlobalBudgetWindow()
	r.gatewayHistoryBudgetMu.Lock()
	defer r.gatewayHistoryBudgetMu.Unlock()
	budget := r.gatewayHistoryGlobalBudget
	if budget.windowStarted.IsZero() || (now.Sub(budget.windowStarted) >= window && !budget.blockedUntil.After(now)) {
		budget = appServerGatewayHistoryBudget{windowStarted: now}
	}
	if budget.blockedUntil.After(now) && !gatewayHistoryRequestBypassesGlobalBlock(request) {
		r.gatewayHistoryGlobalBudget = budget
		return gatewayHistoryBudgetPolicyError(
			id,
			fmt.Sprintf("%s 全局历史下行预算已用尽，请稍后重试（itemsView=%s）", request.method, request.itemsView),
			"history_budget_limited",
			budget.blockedUntil.Sub(now),
			request,
			map[string]any{"scope": "global"},
		)
	}
	r.gatewayHistoryGlobalBudget = budget
	return nil
}

func (r *Router) recordHistoryGlobalResponseBudget(request appServerGatewayPendingHistoryRequest, responseBytes int) {
	if r == nil || request.redactOnly || appServerGatewayHistoryGlobalMaxResponseBytes <= 0 || responseBytes <= 0 {
		return
	}
	now := time.Now()
	window := appServerGatewayHistoryGlobalBudgetWindow()
	r.gatewayHistoryBudgetMu.Lock()
	defer r.gatewayHistoryBudgetMu.Unlock()
	budget := r.gatewayHistoryGlobalBudget
	if budget.windowStarted.IsZero() || (now.Sub(budget.windowStarted) >= window && !budget.blockedUntil.After(now)) {
		budget = appServerGatewayHistoryBudget{windowStarted: now}
	}
	// 核心逻辑：全局预算按进程共享，避免 full/summary/fullRead 或多连接同时拉历史时合计挤爆 5Mbps 链路。
	budget.responseBytes += int64(responseBytes)
	if budget.responseBytes >= appServerGatewayHistoryGlobalMaxResponseBytes {
		budget.blockedUntil = now.Add(window)
	}
	r.gatewayHistoryGlobalBudget = budget
}

func appServerGatewayHistoryGlobalBudgetWindow() time.Duration {
	if appServerGatewayHistoryGlobalWindow > 0 {
		return appServerGatewayHistoryGlobalWindow
	}
	return appServerGatewayHistoryBudgetWindow
}

func copyGatewayStringParams(params map[string]any, keys ...string) map[string]any {
	copied := map[string]any{}
	for _, key := range keys {
		if value, ok := params[key].(string); ok {
			copied[key] = value
		}
	}
	return copied
}

func copyGatewayBoolParams(params map[string]any, keys ...string) map[string]any {
	copied := map[string]any{}
	for _, key := range keys {
		if value, ok := params[key].(bool); ok {
			copied[key] = value
		}
	}
	return copied
}
