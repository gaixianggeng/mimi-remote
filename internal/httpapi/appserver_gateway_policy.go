package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strings"

	"github.com/gorilla/websocket"
)

const gatewayDefaultCollaborationInstructions = `# Collaboration Mode: Default

You are now in Default mode. Any previous instructions for other modes (e.g. Plan mode) are no longer active.

Your active mode changes only when new developer instructions with a different <collaboration_mode> change it; user requests or tool descriptions do not change mode by themselves.`

func (p *appServerGatewayPolicy) validateClientFrame(messageType int, payload []byte) ([]byte, *appServerGatewayPolicyError) {
	return p.validateClientFrameForSink(context.Background(), messageType, payload, 0)
}

func (p *appServerGatewayPolicy) validateClientFrameContext(ctx context.Context, messageType int, payload []byte) ([]byte, *appServerGatewayPolicyError) {
	return p.validateClientFrameForSink(ctx, messageType, payload, 0)
}

func (p *appServerGatewayPolicy) validateClientFrameForSink(ctx context.Context, messageType int, payload []byte, clientSinkGen uint64) ([]byte, *appServerGatewayPolicyError) {
	if p.isClosed() {
		return nil, &appServerGatewayPolicyError{message: "app-server gateway 连接已关闭"}
	}
	if messageType != websocket.TextMessage {
		return nil, &appServerGatewayPolicyError{message: "app-server gateway 只允许 JSON text frame"}
	}
	var frame appServerGatewayFrame
	if err := json.Unmarshal(payload, &frame); err != nil {
		return nil, &appServerGatewayPolicyError{message: "JSON-RPC frame 无效"}
	}
	method := strings.TrimSpace(frame.Method)
	if method == "" {
		if frame.ID != nil && (len(frame.Result) > 0 || len(frame.Error) > 0) {
			rewritten, err := p.validateClientResponse(payload, &frame)
			if err != nil {
				return nil, &appServerGatewayPolicyError{id: frame.ID, message: err.Error()}
			}
			return rewritten, nil
		}
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: "JSON-RPC frame 缺少 method"}
	}
	if method != "initialized" && frame.ID == nil {
		return nil, &appServerGatewayPolicyError{message: "app-server request 必须包含 id"}
	}
	if !p.methodAllowed(method) {
		if isClaudeHandoff(method) && normalizeAppServerRuntimeID(p.runtimeID) == appServerRuntimeClaudeID {
			return nil, gatewayPolicyErrorFromAdmission(frame.ID, &claudeHandoffError{"handoff_unsupported", "当前 Claude 服务不支持安全交接，请更新 Mimi Remote 服务。"})
		}
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: "app-server method 不允许：" + method}
	}
	if err := p.admitClientRequest(frame.ID); err != nil {
		// 在任何登记或 lease 之前拒绝：响应只能按 id 认领，两条同 id 请求同时在途时，
		// 裁剪和授权会落到错误的那条响应上。
		return nil, gatewayPolicyErrorFromAdmission(frame.ID, err)
	}
	params, err := decodeGatewayParams(frame.Params)
	if err != nil {
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: err.Error()}
	}
	requestedMimiTaskTools := false
	if method == "initialize" {
		capabilities, _ := params["capabilities"].(map[string]any)
		requestedMimiTaskTools = capabilities["mimiDynamicTaskToolsV1"] == true
	}
	if method == "thread/start" && !p.allowsMimiTaskTools() {
		delete(params, "dynamicTools")
	}
	if isClaudeHandoff(method) {
		delete(params, "cwd") // 工作目录只从当前连接已授权的会话取得。
	}
	validated, err := p.router.validateGatewayPolicyParams(normalizeAppServerRuntimeID(p.runtimeID), method, params)
	if err != nil {
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: err.Error()}
	}
	if err := p.validateThreadCapability(&frame, method, params, validated, clientSinkGen); err != nil {
		p.router.releaseManagedWorktreePendingUse(validated.pendingManagedWorktreePath)
		return nil, gatewayPolicyErrorFromAdmission(frame.ID, err)
	}
	if policyErr := p.reserveHistoryRequest(frame.ID, method, params, len(payload)); policyErr != nil {
		p.forgetPending(frame.ID)
		return nil, policyErr
	}
	rewritten, err := rewriteGatewaySafeDefaults(payload, normalizeAppServerRuntimeID(p.runtimeID), method, params, validated)
	if err != nil {
		p.cancelPendingHistoryRequest(frame.ID)
		p.forgetPending(frame.ID)
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: err.Error()}
	}
	if p.isClosed() {
		p.cancelPendingHistoryRequest(frame.ID)
		p.forgetPending(frame.ID)
		return nil, &appServerGatewayPolicyError{id: frame.ID, message: "app-server gateway 连接已关闭"}
	}
	if frame.ID != nil {
		if method == "thread/list" && agyThreadListUsesSearchTransaction(p.runtimeID, params) {
			if !p.rememberAgySearchClientRequest(frame.ID) {
				return nil, &appServerGatewayPolicyError{id: frame.ID, message: "app-server gateway 连接已关闭"}
			}
		} else {
			p.rememberPendingClientRequest(frame.ID, method, params)
		}
	}
	if method == "initialize" {
		// 只有完整通过策略校验并即将转发的 initialize 才能更新连接能力。
		// 失败请求不能给后续 thread/start 留下已启用状态。
		p.setMimiTaskToolsEnabled(requestedMimiTaskTools)
	}
	logGatewayForwardedClientTurnSummary(method, rewritten)
	if params["mimiStatusProbe"] != true {
		p.observeCodexClientThreadWatch(method, params)
	}
	return rewritten, nil
}

// gatewayPolicyErrorFromAdmission 把登记失败转成客户端错误；登记耗尽时要求调用方
// 写回错误后关闭连接。
func gatewayPolicyErrorFromAdmission(id *json.RawMessage, err error) *appServerGatewayPolicyError {
	policyErr := &appServerGatewayPolicyError{id: id, message: err.Error()}
	if rejection, ok := err.(*claudeHandoffError); ok {
		policyErr.data = map[string]any{"reason": rejection.reason}
	}
	if errors.Is(err, errGatewayPendingTrackingExhausted) {
		policyErr.resetConnection = true
		policyErr.data = map[string]any{"reason": appServerGatewayTrackingExhaustedReason}
	}
	return policyErr
}

func (p *appServerGatewayPolicy) methodAllowed(method string) bool {
	_, ok := appServerAllowedMethodsForRuntime(p.runtimeID)[method]
	if isClaudeHandoff(method) {
		return ok && normalizeAppServerRuntimeID(p.runtimeID) == appServerRuntimeClaudeID &&
			p.router != nil && p.router.claudeBridgeProbe().supportsClaudeHandoff()
	}
	if ok && method == "skills/list" && normalizeAppServerRuntimeID(p.runtimeID) == appServerRuntimeClaudeID {
		return p.router != nil && p.router.claudeBridgeProbe().supportsClaudeSkillsList()
	}
	return ok
}

func (p *appServerGatewayPolicy) validateThreadCapability(frame *appServerGatewayFrame, method string, params map[string]any, validated appServerGatewayValidatedParams, clientSinkGen uint64) error {
	cwd := validated.cwd
	scope := validated.cwdScope
	scopeOK := validated.cwdScopeOK

	// 续聊预览只需要 App Server 的状态。不读本地占用信息，也不改变旁观监听。
	// 标记只留在本次请求的 pending 上，发往上游时由参数白名单去掉。
	value, appServerOnly := params["mimiAppServerOnly"]
	if appServerOnly && (value != true || p.runtimeID != appServerRuntimeCodexID ||
		(method != "thread/list" && method != "thread/read")) {
		return fmt.Errorf("mimiAppServerOnly 仅允许 Codex thread/list 或 thread/read 使用 true")
	}

	if _, present := params["mimiStatusProbe"]; present {
		if method != "thread/turns/list" || !p.validDesktopProbe(params, clientSinkGen) {
			return fmt.Errorf("无效的会话状态查询")
		}
	}
	switch method {
	case claudeHandoffPrepare, claudeHandoffFinish:
		return p.validateClaudeHandoff(method, params)
	case "thread/readState/update":
		return p.validateReadStateEdit(params, clientSinkGen)
	case "thread/list", "thread/start":
		if method == "thread/start" {
			proposal, err := gatewayMimiTaskProposalParam(p.runtimeID, method, params)
			if err != nil {
				return err
			}
			if proposal != nil {
				parent, ok := p.allowedThread(proposal.parentThreadID)
				if !ok || normalizeAppServerRuntimeID(parent.runtimeID) != appServerRuntimeClaudeID {
					return fmt.Errorf("thread/start.mimiTaskProposal.parentThreadId 未由当前 Claude gateway 连接授权")
				}
				if parent.readOnly || parent.pushSeededOnly {
					return fmt.Errorf("thread/start.mimiTaskProposal.parentThreadId 是只读子会话")
				}
				// proposal 在 adapter 内还会按随机 ID 与原 cwd 复验；gateway 先把它绑定到
				// 本连接已授权的父会话及同一 canonical cwd，不能只相信客户端传入的 cwd。
				if !scopeOK || parent.scopeID != scope.id || parent.cwd != scope.realPath {
					return fmt.Errorf("thread/start.cwd 必须精确匹配任务提议父会话的工作目录")
				}
			}
		}
		if method == "thread/list" {
			var readStateIDs map[string]struct{}
			if _, present := params["includedThreadIds"]; present {
				readStateIDs = p.readStateBatchIDs(params, clientSinkGen)
				if readStateIDs == nil {
					return fmt.Errorf("thread/list.includedThreadIds 只允许复核当前连接已授权的会话")
				}
			}
			agySearch := agyThreadListUsesSearchTransaction(p.runtimeID, params)
			explicitAgySearch := agySearch && params["cwd"] != nil
			if err := validateGatewayThreadListParams(params); err != nil {
				return err
			}
			if err := validateGatewayThreadListSearchTerm(p.runtimeID, params); err != nil {
				return err
			}
			if direction, ok := gatewayStringParam(params, "sortDirection"); ok {
				if direction == "asc" && !explicitAgySearch {
					return fmt.Errorf("thread/list.sortDirection 不支持：%s", params["sortDirection"])
				}
				if explicitAgySearch {
					params["sortDirection"] = direction
				}
			}
			var search *agyGlobalListSearch
			if agySearch {
				var authorizedDirs []string
				if validated.hasCWD {
					authorizedDirs = []string{scope.realPath}
				} else if rawDirs := params["cwd"]; rawDirs != nil {
					dirs, ok := rawDirs.([]any)
					if !ok || len(dirs) == 0 {
						return fmt.Errorf("thread/list.cwd 必须是非空字符串或非空字符串数组")
					}
					for _, dir := range dirs {
						path, ok := dir.(string)
						if !ok || strings.TrimSpace(path) == "" {
							return fmt.Errorf("thread/list.cwd 必须是非空字符串或非空字符串数组")
						}
						allowed, ok := p.router.gatewayReadOnlyScopeForHistoryPath(path)
						if !ok {
							return fmt.Errorf("thread/list.cwd 必须来自 projects allowlist 或 browse_roots")
						}
						authorizedDirs = append(authorizedDirs, allowed.realPath)
					}
					slices.Sort(authorizedDirs)
					authorizedDirs = slices.Compact(authorizedDirs)
				}
				search = &agyGlobalListSearch{
					term:          adapterThreadListSearchLower(agyGlobalThreadListSearchTerm(p.runtimeID, params)),
					query:         gatewayAgyGlobalListQuery(p.runtimeID, params, authorizedDirs),
					dirs:          authorizedDirs,
					worktreeEpoch: p.router.managedWorktreeLifecycleEpoch.Load(),
				}
			}
			if search != nil || !validated.hasCWD {
				// 受控全局发现只依赖 cwd → 项目 / browse-root / git common-dir 的映射
				// （见 sanitizeThreadListResponse），与 runtime 无关：Claude 的 thread
				// 载荷同样带 cwd 与 gitInfo，裁剪逻辑逐字适用。此前限定 codex 是保守
				// 起见，代价是 Claude 会话在「会话」tab 完全不可见，只能逐目录去翻。
				if err := p.resolveGlobalListCursorForSearch(params, search); err != nil {
					return err
				}
				limit := int64(appServerGatewayThreadListMaxLimit)
				if value, ok := params["limit"]; ok && value != nil {
					limit, _ = gatewayJSONNumberInt64(value)
				} else if search != nil {
					// 省略 limit 时沿用 Antigravity 适配器的客户端页长。
					limit = 25
				}
				upstreamCursor, _ := params["cursor"].(string)
				if search != nil {
					search.startCursor = upstreamCursor
					search.params = sanitizedGatewayThreadListParams(p.runtimeID, params)
				}
				return p.rememberPendingThreadRequest(frame.ID, appServerGatewayPendingThreadRequest{
					appServerOnly:    appServerOnly,
					readStateIDs:     readStateIDs,
					method:           method,
					cwd:              cwd,
					scopeID:          scope.id,
					responseLimit:    limit,
					responseLimitSet: true,
					globalDiscovery:  search == nil || len(search.dirs) == 0,
					upstreamCursor:   upstreamCursor,
					agySearch:        search,
					clientSinkGen:    clientSinkGen,
				})
			}
			// 普通单目录列表仍透传适配器游标，网关签发的游标只能通过上面的授权查询解析。
			if normalizeAppServerRuntimeID(p.runtimeID) == appServerRuntimeAgyID &&
				strings.HasPrefix(gatewayOptionalStringParam(params, "cursor"), gatewayGlobalListTokenPrefix) {
				return fmt.Errorf("thread/list.cursor 已失效或不属于当前授权连接或查询")
			}
		}
		if err := p.rememberPendingThreadRequest(frame.ID, appServerGatewayPendingThreadRequest{
			appServerOnly:       appServerOnly,
			method:              method,
			cwd:                 cwd,
			scopeID:             scope.id,
			managedWorktreePath: validated.pendingManagedWorktreePath,
			clientSinkGen:       clientSinkGen,
		}); err != nil {
			return err
		}
	case "thread/search":
		if err := validateGatewayThreadSearchParams(params); err != nil {
			return err
		}
		limit := int64(0)
		limitSet := false
		if value, ok := params["limit"]; ok && value != nil {
			limit, _ = gatewayJSONNumberInt64(value)
			limitSet = true
		}
		if err := p.rememberPendingThreadSearchResponse(frame.ID, limit, limitSet); err != nil {
			return err
		}
	case "thread/resume":
		if err := validateGatewayThreadResumeParams(params); err != nil {
			return err
		}
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		if !scopeOK || scope.id != thread.scopeID {
			return fmt.Errorf("%s.cwd 必须匹配已授权 thread 的工作区", method)
		}
		if validated.releaseWriterWhenIdle && gatewayThreadRejectsWrites(thread) {
			return fmt.Errorf("%s 不能用于只读会话", gatewayReleaseWriterWhenIdleParam)
		}
		if err := p.rememberPendingThreadResponseWithManagedUse(frame.ID, method, cwd, scope.id, validated.pendingManagedWorktreePath); err != nil {
			return err
		}
	case "thread/takeover":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		// 接管的对象恰好是 canAcceptDirectInput=false 的会话，所以不套
		// gatewayThreadRejectsWrites；但 browse / 子会话这类协议只读线程，以及仅靠推送定位补种的
		// pushSeededOnly 会话（缺少当前运行时写权限证据）均不能接管。
		if thread.readOnly {
			return fmt.Errorf("%s.threadId 是只读子会话，不能接管", method)
		}
		if thread.pushSeededOnly {
			return fmt.Errorf("%s.threadId 当前仅由推送定位恢复只读访问，请先调用 thread/read 读取会话后再接管", method)
		}
		if !scopeOK || scope.id != thread.scopeID {
			return fmt.Errorf("%s.cwd 必须匹配已授权 thread 的工作区", method)
		}
		// 响应与 thread/resume 同形状；登记 pending 让响应里的 canAcceptDirectInput=true
		// 覆盖缓存的 false，否则接管后 turn/start 仍会被本连接拒绝。
		if err := p.rememberPendingThreadResponseWithManagedUse(frame.ID, method, cwd, scope.id, validated.pendingManagedWorktreePath); err != nil {
			return err
		}
	case "thread/fork":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		if gatewayThreadRejectsWrites(thread) {
			return gatewayWriteRejectionError(method, thread, "不能执行写操作")
		}
		if !scopeOK {
			return fmt.Errorf("%s.cwd 必须来自已授权工作区", method)
		}
		if p.runtimeID == appServerRuntimeAgyID && (thread.cwd != cwd || thread.scopeID != scope.id) {
			return fmt.Errorf("Antigravity 仅允许在原工作区复制会话")
		}
		if err := p.rememberPendingThreadRequest(frame.ID, appServerGatewayPendingThreadRequest{
			method: method, cwd: cwd, scopeID: scope.id, threadID: threadID,
			managedWorktreePath: validated.pendingManagedWorktreePath,
		}); err != nil {
			return err
		}
	case "thread/read", "thread/turns/list", "thread/items/list", "thread/queue/list", "thread/queue/start", "thread/settings/update",
		"thread/name/set", "thread/compact/start", "thread/unsubscribe", "thread/goal/get", "thread/goal/set",
		"thread/goal/clear", "review/start":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		if gatewayMethodMutatesThread(method) && gatewayThreadRejectsWrites(thread) {
			return gatewayWriteRejectionError(method, thread, "不能执行写操作")
		}
		if method == "thread/queue/start" {
			// 上游允许省略 id 启动队首，但用户确认后队列可能已经变化。
			id, valid := gatewayStringParam(params, "queuedSubmissionId")
			if !valid || len(id) > 256 || len(threadID) > 256 || strings.ContainsAny(id+threadID, "\x00\r\n") ||
				id != params["queuedSubmissionId"] || threadID != params["threadId"] {
				return fmt.Errorf("%s 必须明确指定会话和已确认的排队消息", method)
			}
			if scope, ok := p.router.gatewayScopeForPath(thread.cwd); !ok || thread.cwdMissing || scope.id != thread.scopeID {
				return fmt.Errorf("%s.threadId 不在当前授权工作区内", method)
			}
		}
		if method == "thread/read" {
			if err := p.rememberPendingThreadRequest(frame.ID, appServerGatewayPendingThreadRequest{
				appServerOnly:          appServerOnly,
				method:                 method,
				threadID:               threadID,
				requireReadValidation:  appServerOnly || thread.readOnly || thread.pushSeededOnly,
				expectedReadScopeID:    thread.scopeID,
				expectedReadCWDMissing: thread.cwdMissing,
			}); err != nil {
				return err
			}
		}
		if method == "thread/turns/list" {
			if err := validateGatewayThreadTurnsListParams(p.runtimeID, params); err != nil {
				return err
			}
			if err := p.rememberPendingThreadRequest(frame.ID, appServerGatewayPendingThreadRequest{
				method: method, threadID: threadID,
				scopeID: thread.scopeID, clientSinkGen: clientSinkGen,
				historyPageChunks: params["mimiHistoryChunks"] == true,
				statusProbe:       params["mimiStatusProbe"] == true,
			}); err != nil {
				return err
			}
		}
		if method == "thread/items/list" || method == "thread/queue/list" {
			if err := validateGatewaySimplePageParams(method, params, 250); err != nil {
				return err
			}
		}
		if method == "thread/items/list" {
			if turnID, exists := params["turnId"]; exists && turnID != nil {
				if text, ok := turnID.(string); !ok || strings.TrimSpace(text) == "" {
					return fmt.Errorf("thread/items/list.turnId 必须是非空字符串或 null")
				}
			}
			if direction, exists := params["sortDirection"]; exists && direction != nil {
				if text, ok := direction.(string); !ok || (text != "asc" && text != "desc") {
					return fmt.Errorf("thread/items/list.sortDirection 只支持 asc/desc")
				}
			}
			turnID, _ := params["turnId"].(string)
			if err := p.rememberPendingThreadRequest(frame.ID, appServerGatewayPendingThreadRequest{
				method: method, threadID: threadID, itemsTurnID: turnID,
				scopeID: thread.scopeID, clientSinkGen: clientSinkGen,
				historyPageChunks: params["mimiHistoryChunks"] == true,
			}); err != nil {
				return err
			}
		}
		if method == "thread/settings/update" {
			if gatewayThreadRejectsWrites(thread) {
				return gatewayWriteRejectionError(method, thread, "不能修改设置")
			}
			if validated.hasCWD && (!scopeOK || scope.id != thread.scopeID) {
				return fmt.Errorf("%s.cwd 必须匹配已授权 thread 的工作区", method)
			}
		}
		if method == "thread/goal/set" {
			if err := validateGatewayGoalSetParams(params); err != nil {
				return err
			}
		}
		if method == "thread/name/set" {
			if err := validateGatewayThreadSetNameParams(params); err != nil {
				return err
			}
		}
		if method == "review/start" {
			if err := validateGatewayReviewStartParams(params); err != nil {
				return err
			}
		}
	case "thread/archive", "thread/unarchive":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		if gatewayThreadRejectsWrites(thread) {
			return gatewayWriteRejectionError(method, thread, "不能执行写操作")
		}
	case "turn/start":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		if gatewayThreadRejectsWrites(thread) {
			return gatewayWriteRejectionError(method, thread, "不能接受直接输入")
		}
		// 项目作用域：同项目内目录都可用；browse 作用域：scope id 是 canonical cwd 的
		// hash，等价于精确目录绑定，不允许切到允许根下的 sibling 目录。
		if !scopeOK || scope.id != thread.scopeID {
			return fmt.Errorf("%s.cwd 必须匹配已授权 thread 的工作区", method)
		}
	case "thread/queue/add":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		if gatewayThreadRejectsWrites(thread) {
			return gatewayWriteRejectionError(method, thread, "不能接受输入")
		}
		if _, ok := gatewayStringParam(params, "clientUserMessageId"); !ok {
			return fmt.Errorf("%s.clientUserMessageId 不能为空", method)
		}
		if err := p.validateThreadInputPaths(method, params, thread); err != nil {
			return err
		}
	case "turn/steer":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		if gatewayThreadRejectsWrites(thread) {
			return gatewayWriteRejectionError(method, thread, "不能接受直接输入")
		}
		if _, ok := gatewayStringParam(params, "expectedTurnId"); !ok {
			return fmt.Errorf("%s.expectedTurnId 不能为空", method)
		}
		if err := p.validateThreadInputPaths(method, params, thread); err != nil {
			return err
		}
	case "turn/interrupt":
		threadID, ok := gatewayStringParam(params, "threadId")
		if !ok {
			return fmt.Errorf("%s.threadId 不能为空", method)
		}
		thread, ok := p.allowedThread(threadID)
		if !ok {
			return fmt.Errorf("%s.threadId 未由当前 gateway 连接授权", method)
		}
		if gatewayThreadRejectsWrites(thread) {
			return gatewayWriteRejectionError(method, thread, "无法从远程中断")
		}
	}
	return nil
}

type gatewayMimiTaskProposal struct {
	id             string
	parentThreadID string
}

func gatewayMimiTaskProposalParam(runtimeID string, method string, params map[string]any) (*gatewayMimiTaskProposal, error) {
	raw, exists := params["mimiTaskProposal"]
	if !exists {
		return nil, nil
	}
	if normalizeAppServerRuntimeID(runtimeID) != appServerRuntimeClaudeID || method != "thread/start" {
		return nil, fmt.Errorf("mimiTaskProposal 只允许 Claude thread/start 使用")
	}
	object, ok := raw.(map[string]any)
	if !ok || len(object) != 2 {
		return nil, fmt.Errorf("thread/start.mimiTaskProposal 必须只包含 id 与 parentThreadId")
	}
	id, idOK := object["id"].(string)
	parentThreadID, parentOK := object["parentThreadId"].(string)
	if !idOK || !parentOK || id == "" || parentThreadID == "" || id != strings.TrimSpace(id) || parentThreadID != strings.TrimSpace(parentThreadID) || len(id) > 256 || len(parentThreadID) > 256 || strings.ContainsAny(id+parentThreadID, "\x00\r\n") {
		return nil, fmt.Errorf("thread/start.mimiTaskProposal.id 与 parentThreadId 必须是有效非空字符串")
	}
	return &gatewayMimiTaskProposal{id: id, parentThreadID: parentThreadID}, nil
}

func gatewayThreadRejectsWrites(thread appServerGatewayAllowedThread) bool {
	return thread.readOnly || thread.pushSeededOnly || (thread.directInputKnown && !thread.canAcceptDirectInput)
}

// gatewayWriteRejectionError 区分四类只读/禁写拒绝原因（C11/C14）：
// 1) 原工作目录已移动或删除（cwdMissing）；
// 2) 仅由推送定位补种、缺少当前运行时写权限证据（pushSeededOnly）；
// 3) 结构性只读子会话 / browse 只读（readOnly）；
// 4) 电脑端其他进程正在持有或运行该会话（!readOnly && directInputKnown && !canAcceptDirectInput）。
func gatewayWriteRejectionError(method string, thread appServerGatewayAllowedThread, action string) error {
	if thread.cwdMissing {
		return fmt.Errorf("%s.threadId 原工作目录已移动或删除，当前仅支持只读查看，%s", method, action)
	}
	if thread.pushSeededOnly {
		return fmt.Errorf("%s.threadId 当前仅由推送定位恢复只读访问，请先通过 thread/read 读取会话后再尝试，%s", method, action)
	}
	if thread.readOnly {
		return fmt.Errorf("%s.threadId 是只读子会话，%s", method, action)
	}
	return fmt.Errorf("%s.threadId 当前正由电脑端其他进程持有或运行，%s，请等待结束后刷新", method, action)
}

func gatewayMethodMutatesThread(method string) bool {
	switch method {
	case "thread/name/set", "thread/compact/start", "thread/goal/set", "thread/goal/clear", "thread/settings/update", "thread/queue/start", "review/start":
		return true
	default:
		return false
	}
}

func validateGatewaySimplePageParams(method string, params map[string]any, maxLimit int64) error {
	if value, ok := params["limit"]; ok && value != nil {
		limit, valid := gatewayJSONNumberInt64(value)
		if !valid || limit <= 0 || limit > maxLimit {
			return fmt.Errorf("%s.limit 必须是 1 到 %d 的整数", method, maxLimit)
		}
	}
	if value, ok := params["cursor"]; ok && value != nil {
		if text, valid := value.(string); !valid || strings.TrimSpace(text) == "" || len(text) > 2048 {
			return fmt.Errorf("%s.cursor 必须是有效游标", method)
		}
	}
	return nil
}

func (p *appServerGatewayPolicy) validateThreadInputPaths(method string, params map[string]any, thread appServerGatewayAllowedThread) error {
	inputPaths, err := collectUserInputPaths(method, params)
	if err != nil {
		return err
	}
	if len(inputPaths) == 0 {
		return nil
	}
	var scope gatewayScope
	var scopeOK bool
	if strings.TrimSpace(thread.cwd) != "" {
		scope, scopeOK = p.router.gatewayScopeForPath(thread.cwd)
	}
	for _, path := range inputPaths {
		if _, ok := p.router.projectForGatewayPath(path); ok {
			continue
		}
		// turn/steer 不携带 cwd，只能根据已授权 thread 的 cwd 还原 browse/worktree 精确边界。
		if scopeOK && scope.id == thread.scopeID && (scope.browse || scope.managed) && gatewayScopeContainsPath(scope, path) {
			continue
		}
		return fmt.Errorf("%s.input path 必须来自 projects allowlist", method)
	}
	return nil
}

func (p *appServerGatewayPolicy) validateClientResponse(payload []byte, frame *appServerGatewayFrame) ([]byte, error) {
	if frame.ID == nil {
		return nil, fmt.Errorf("JSON-RPC response 缺少 id")
	}
	request, ok := p.pendingServerRequest(frame.ID)
	if !ok {
		return nil, fmt.Errorf("JSON-RPC response id 未由 app-server 发起")
	}
	var rewritten []byte
	if request.method == "item/tool/call" {
		var err error
		rewritten, err = rewriteMimiTaskDynamicResponse(payload)
		if err != nil {
			return nil, err
		}
	} else if isPermissionsApprovalMethod(request.method) {
		var err error
		rewritten, err = rewriteGatewayPermissionsApprovalResponse(payload, request.requestedPermissions)
		if err != nil {
			return nil, err
		}
	} else if len(frame.Error) > 0 {
		rewritten = payload
	} else if len(frame.Result) == 0 {
		return nil, fmt.Errorf("JSON-RPC response 缺少 result")
	} else {
		rewritten = payload
	}
	// 只有 response 结构和必要改写全部成功后才消费 pending。
	// 坏帧或策略拒绝仍可重试，且断线重放仍对应真实 outstanding request。
	if !p.submitPendingRequest(frame.ID, request) {
		return nil, fmt.Errorf("JSON-RPC response id 已被处理")
	}
	if request.method == "item/tool/call" && p.router != nil {
		p.router.completeMimiTaskDynamicClaim(request.dynamicToolClaimKey, p)
	}
	return rewritten, nil
}

func rewriteGatewayPermissionsApprovalResponse(payload []byte, requested map[string]any) ([]byte, error) {
	var frame map[string]any
	decoder := json.NewDecoder(bytes.NewReader(payload))
	decoder.UseNumber()
	if err := decoder.Decode(&frame); err != nil {
		return nil, fmt.Errorf("JSON-RPC response 无效")
	}
	granted := map[string]any{}
	if result, ok := frame["result"].(map[string]any); ok {
		if candidate, ok := result["permissions"].(map[string]any); ok {
			if normalized, valid := sanitizedGatewayPermissionProfile(candidate); valid && gatewayJSONSubset(normalized, requested) {
				granted = normalized
			}
		}
	}
	frame["result"] = map[string]any{
		"permissions":      granted,
		"scope":            "turn",
		"strictAutoReview": true,
	}
	delete(frame, "error")
	rewritten, err := json.Marshal(frame)
	if err != nil {
		return nil, fmt.Errorf("重写 permissions approval response 失败：%w", err)
	}
	return rewritten, nil
}

func gatewayJSONSubset(candidate any, requested any) bool {
	switch typed := candidate.(type) {
	case map[string]any:
		available, ok := requested.(map[string]any)
		if !ok {
			return len(typed) == 0
		}
		for key, value := range typed {
			requestedValue, exists := available[key]
			if !exists || !gatewayJSONSubset(value, requestedValue) {
				return false
			}
		}
		return true
	case []any:
		available, ok := requested.([]any)
		if !ok {
			return len(typed) == 0
		}
		used := make([]bool, len(available))
		for _, value := range typed {
			matched := false
			for index, requestedValue := range available {
				if !used[index] && gatewayJSONSubset(value, requestedValue) {
					used[index] = true
					matched = true
					break
				}
			}
			if !matched {
				return false
			}
		}
		return true
	default:
		return reflect.DeepEqual(candidate, requested)
	}
}

func sanitizedGatewayPermissionProfile(raw map[string]any) (map[string]any, bool) {
	if !gatewayObjectHasOnlyKeys(raw, "fileSystem", "network") {
		return nil, false
	}
	safe := map[string]any{}
	if value, exists := raw["fileSystem"]; exists && value != nil {
		fileSystem, ok := value.(map[string]any)
		if !ok {
			return nil, false
		}
		normalized, ok := sanitizedGatewayFileSystemPermissions(fileSystem)
		if !ok {
			return nil, false
		}
		safe["fileSystem"] = normalized
	}
	if value, exists := raw["network"]; exists && value != nil {
		network, ok := value.(map[string]any)
		if !ok || !gatewayObjectHasOnlyKeys(network, "enabled") {
			return nil, false
		}
		normalized := map[string]any{}
		if enabled, exists := network["enabled"]; exists && enabled != nil {
			value, ok := enabled.(bool)
			if !ok {
				return nil, false
			}
			normalized["enabled"] = value
		}
		safe["network"] = normalized
	}
	return safe, true
}

func sanitizedGatewayFileSystemPermissions(raw map[string]any) (map[string]any, bool) {
	if !gatewayObjectHasOnlyKeys(raw, "entries", "globScanMaxDepth", "read", "write") {
		return nil, false
	}
	safe := map[string]any{}
	for _, key := range []string{"read", "write"} {
		value, exists := raw[key]
		if !exists || value == nil {
			continue
		}
		items, ok := value.([]any)
		if !ok {
			return nil, false
		}
		normalized := make([]any, 0, len(items))
		for _, item := range items {
			path, ok := item.(string)
			path = strings.TrimSpace(path)
			if !ok || path == "" || strings.ContainsRune(path, '\x00') {
				return nil, false
			}
			normalized = append(normalized, path)
		}
		safe[key] = normalized
	}
	if value, exists := raw["globScanMaxDepth"]; exists && value != nil {
		depth, ok := gatewayJSONNumberInt64(value)
		if !ok || depth < 1 {
			return nil, false
		}
		safe["globScanMaxDepth"] = depth
	}
	if value, exists := raw["entries"]; exists && value != nil {
		items, ok := value.([]any)
		if !ok {
			return nil, false
		}
		normalized := make([]any, 0, len(items))
		for _, item := range items {
			entry, ok := item.(map[string]any)
			if !ok || !gatewayObjectHasOnlyKeys(entry, "access", "path") {
				return nil, false
			}
			access, ok := entry["access"].(string)
			if !ok || (access != "read" && access != "write" && access != "deny") {
				return nil, false
			}
			path, ok := entry["path"].(map[string]any)
			if !ok {
				return nil, false
			}
			normalizedPath, ok := sanitizedGatewayFileSystemPath(path)
			if !ok {
				return nil, false
			}
			normalized = append(normalized, map[string]any{"access": access, "path": normalizedPath})
		}
		safe["entries"] = normalized
	}
	return safe, true
}

func sanitizedGatewayFileSystemPath(raw map[string]any) (map[string]any, bool) {
	pathType, ok := raw["type"].(string)
	if !ok {
		return nil, false
	}
	switch pathType {
	case "path":
		path, ok := raw["path"].(string)
		path = strings.TrimSpace(path)
		if !ok || path == "" || strings.ContainsRune(path, '\x00') || !gatewayObjectHasOnlyKeys(raw, "type", "path") {
			return nil, false
		}
		return map[string]any{"type": pathType, "path": path}, true
	case "glob_pattern":
		pattern, ok := raw["pattern"].(string)
		if !ok || strings.TrimSpace(pattern) == "" || strings.ContainsRune(pattern, '\x00') || !gatewayObjectHasOnlyKeys(raw, "type", "pattern") {
			return nil, false
		}
		return map[string]any{"type": pathType, "pattern": pattern}, true
	case "special":
		value, ok := raw["value"].(map[string]any)
		if !ok || !gatewayObjectHasOnlyKeys(raw, "type", "value") {
			return nil, false
		}
		normalized, ok := sanitizedGatewaySpecialFileSystemPath(value)
		if !ok {
			return nil, false
		}
		return map[string]any{"type": pathType, "value": normalized}, true
	default:
		return nil, false
	}
}

func sanitizedGatewaySpecialFileSystemPath(raw map[string]any) (map[string]any, bool) {
	kind, ok := raw["kind"].(string)
	if !ok {
		return nil, false
	}
	switch kind {
	case "root", "minimal", "tmpdir", "slash_tmp":
		if !gatewayObjectHasOnlyKeys(raw, "kind") {
			return nil, false
		}
		return map[string]any{"kind": kind}, true
	case "project_roots":
		if !gatewayObjectHasOnlyKeys(raw, "kind", "subpath") {
			return nil, false
		}
		safe := map[string]any{"kind": kind}
		if subpath, exists := raw["subpath"]; exists && subpath != nil {
			value, ok := subpath.(string)
			if !ok || strings.ContainsRune(value, '\x00') {
				return nil, false
			}
			safe["subpath"] = value
		}
		return safe, true
	case "unknown":
		if !gatewayObjectHasOnlyKeys(raw, "kind", "path", "subpath") {
			return nil, false
		}
		path, ok := raw["path"].(string)
		if !ok || strings.TrimSpace(path) == "" || strings.ContainsRune(path, '\x00') {
			return nil, false
		}
		safe := map[string]any{"kind": kind, "path": path}
		if subpath, exists := raw["subpath"]; exists && subpath != nil {
			value, ok := subpath.(string)
			if !ok || strings.ContainsRune(value, '\x00') {
				return nil, false
			}
			safe["subpath"] = value
		}
		return safe, true
	default:
		return nil, false
	}
}

func gatewayObjectHasOnlyKeys(value map[string]any, allowed ...string) bool {
	set := make(map[string]struct{}, len(allowed))
	for _, key := range allowed {
		set[key] = struct{}{}
	}
	for key := range value {
		if _, ok := set[key]; !ok {
			return false
		}
	}
	return true
}

func isPermissionsApprovalMethod(method string) bool {
	return strings.Contains(strings.ToLower(strings.TrimSpace(method)), "permissions/requestapproval")
}

func rewriteGatewaySafeDefaults(payload []byte, runtimeID string, method string, params map[string]any, validated appServerGatewayValidatedParams) ([]byte, error) {
	var sanitized map[string]any
	switch method {
	case "initialize":
		sanitized = sanitizedGatewayInitializeParams(params)
	case "initialized", "model/list", "account/rateLimits/read", "account/usage/read":
		sanitized = map[string]any{}
	case "skills/list":
		sanitized = sanitizedGatewaySkillsListParams(params, validated.cwd)
	case "permissionProfile/list":
		sanitized = sanitizedGatewayPermissionProfileListParams(params, validated.cwd)
	case "slashCommand/list":
		sanitized = sanitizedGatewaySlashCommandListParams(params, validated.cwd)
	case "plugin/installed":
		sanitized = sanitizedGatewayPluginInstalledParams(validated.cwd)
	case "thread/list":
		sanitized = sanitizedGatewayThreadListParams(runtimeID, params)
		// 只有已逐条验权的 Codex 回执补查会保留 includedThreadIds。
		// 省略提供方会漏掉非默认来源的会话，显式空数组仍受这些 ID 限制。
		if _, batch := sanitized["includedThreadIds"]; batch {
			sanitized["modelProviders"] = []string{}
		}
	case "thread/search":
		sanitized = sanitizedGatewayThreadSearchParams(params)
	case "thread/readState/update":
		sanitized = copyGatewayParams(params, "threadId", "expectedRevision", "operation")
	case "thread/read":
		sanitized = map[string]any{"threadId": params["threadId"], "includeTurns": false}
	case "thread/turns/list":
		sanitized = sanitizedGatewayThreadTurnsListParams(runtimeID, params)
	case "thread/items/list":
		sanitized = copyGatewayParams(params, "threadId", "turnId", "cursor", "limit", "sortDirection")
	case "thread/queue/list":
		sanitized = copyGatewayParams(params, "threadId", "cursor", "limit")
	case "thread/queue/start":
		sanitized = copyGatewayParams(params, "threadId", "queuedSubmissionId")
	case "thread/queue/add":
		sanitized = copyGatewayParams(params, "threadId", "input", "clientUserMessageId")
	case "thread/settings/update":
		sanitized = sanitizedGatewayThreadSettingsParams(runtimeID, params, validated.cwd)
	case "thread/goal/get", "thread/goal/clear":
		sanitized = copyGatewayParams(params, "threadId")
	case "thread/goal/set":
		sanitized = sanitizedGatewayGoalSetParams(params)
	case "thread/name/set":
		sanitized = copyGatewayParams(params, "threadId", "name")
	case "thread/compact/start", "thread/unsubscribe":
		sanitized = copyGatewayParams(params, "threadId")
	case "thread/archive", "thread/unarchive":
		sanitized = copyGatewayParams(params, "threadId")
	case "review/start":
		sanitized = sanitizedGatewayReviewStartParams(params)
	case "thread/start", "thread/resume", "thread/fork":
		sanitized = sanitizedGatewayThreadParams(runtimeID, method, params)
		if validated.releaseWriterWhenIdle {
			// Only shorten the final subscriber's idle grace period for this load.
			// Never forward client-supplied Codex configuration.
			sanitized["config"] = map[string]any{"thread_unload_delay_secs": 0}
		}
	case claudeHandoffPrepare:
		sanitized = copyGatewayParams(params, "threadId", "revision", "target", "turnId", "cwd")
	case claudeHandoffFinish:
		sanitized = copyGatewayParams(params, "threadId", "handoffId")
	case "thread/takeover":
		// 历史另走分页接口，接管响应只需要 thread 本体。
		sanitized = copyGatewayParams(params, "threadId", "cwd")
		sanitized["excludeTurns"] = true
	case "turn/start":
		sanitized = sanitizedGatewayTurnParams(runtimeID, params, validated.cwd)
	case "turn/steer":
		sanitized = sanitizedGatewayTurnSteerParams(params)
	case "turn/interrupt":
		sanitized = copyGatewayParams(params, "threadId", "turnId")
	default:
		return payload, nil
	}
	// 无 cwd thread/list 的连接级 opaque cursor 会在 capability 校验时就地
	// 还原；即使 sanitized 与已变更的 params 相等，也必须重建 frame，不能把
	// 客户端 token 从原始 payload 直接透传给 upstream。
	// Claude 交接的 cwd 也已就地替换或移除。
	if reflect.DeepEqual(params, sanitized) && method != "thread/list" && !isClaudeHandoff(method) && !validated.rewroteLocalImagePath {
		return payload, nil
	}
	var frame map[string]any
	decoder := json.NewDecoder(bytes.NewReader(payload))
	decoder.UseNumber()
	if err := decoder.Decode(&frame); err != nil {
		return nil, fmt.Errorf("JSON-RPC frame 无效")
	}
	if method == "account/usage/read" {
		// mimiForceRefresh 是移动端与 agentd 的私有提示；上游 schema 没有 params，必须完整剥离。
		delete(frame, "params")
	} else {
		frame["params"] = sanitized
	}
	rewritten, err := json.Marshal(frame)
	if err != nil {
		return nil, fmt.Errorf("重写 app-server 安全参数失败：%w", err)
	}
	return rewritten, nil
}

func sanitizedGatewaySkillsListParams(params map[string]any, cwd string) map[string]any {
	// 移动端只能扫描一个已经授权的工作区，不能借 skills/list 枚举任意目录。
	safe := map[string]any{"cwds": []any{cwd}}
	if forceReload, ok := gatewayBoolParam(params, "forceReload"); ok {
		safe["forceReload"] = forceReload
	}
	return safe
}

func sanitizedGatewaySlashCommandListParams(params map[string]any, cwd string) map[string]any {
	// 只转发授权后的 cwd、执行边界类型与刷新标记；writableRoots 等字段对命令目录没有意义。
	safe := map[string]any{"cwd": cwd}
	if sandboxType, ok := gatewaySlashCommandSandboxType(params["sandboxPolicy"]); ok {
		safe["sandboxPolicy"] = map[string]any{"type": sandboxType}
	}
	if forceReload, ok := gatewayBoolParam(params, "forceReload"); ok {
		safe["forceReload"] = forceReload
	}
	return safe
}

func sanitizedGatewayPluginInstalledParams(cwd string) map[string]any {
	// @ 候选只需要当前授权工作区内已安装的插件；不开放安装建议，避免把只读入口变成安装入口。
	return map[string]any{"cwds": []any{cwd}}
}

func sanitizedGatewayPermissionProfileListParams(params map[string]any, cwd string) map[string]any {
	// 权限配置档案由当前工作区配置层解析；只保留受控 cwd 与分页字段。
	safe := map[string]any{"cwd": cwd}
	if cursor, ok := gatewayStringParam(params, "cursor"); ok {
		safe["cursor"] = cursor
	}
	if limit, ok := gatewayJSONNumberInt64(params["limit"]); ok && limit >= 0 && limit <= 250 {
		safe["limit"] = limit
	}
	return safe
}

func sanitizedGatewayGoalSetParams(params map[string]any) map[string]any {
	// 目标本身由 Codex app-server 管理；gateway 只保留协议字段，避免把移动端额外配置透传到运行时。
	safe := copyGatewayParams(params, "threadId", "objective", "status", "tokenBudget")
	if _, ok := params["tokenBudget"]; !ok {
		if value, ok := params["token_budget"]; ok {
			safe["tokenBudget"] = value
		}
	}
	return safe
}

func validateGatewayThreadSetNameParams(params map[string]any) error {
	name, ok := gatewayStringParam(params, "name")
	if !ok {
		return fmt.Errorf("thread/name/set.name 必须是非空字符串")
	}
	// 名称只是列表展示字段，限制到足够日常使用的长度，避免移动端误把正文当作标题上传。
	if len(name) > 256 {
		return fmt.Errorf("thread/name/set.name 不能超过 256 bytes")
	}
	return nil
}

func validateGatewayReviewStartParams(params map[string]any) error {
	if delivery, exists := params["delivery"]; exists && delivery != nil {
		value, ok := delivery.(string)
		if !ok || strings.TrimSpace(value) != "inline" {
			// detached 会创建一个新 thread；第一批先只开放原 thread 内 review，避免绕过 thread 授权登记。
			return fmt.Errorf("review/start.delivery 只允许 inline")
		}
	}
	target, ok := params["target"].(map[string]any)
	if !ok {
		return fmt.Errorf("review/start.target 必须是对象")
	}
	targetType, ok := gatewayStringParam(target, "type")
	if !ok {
		return fmt.Errorf("review/start.target.type 不能为空")
	}
	requireNonEmptyString := func(key string) error {
		if _, ok := gatewayStringParam(target, key); !ok {
			return fmt.Errorf("review/start.target.%s 不能为空", key)
		}
		return nil
	}
	switch targetType {
	case "uncommittedChanges":
		return nil
	case "baseBranch":
		return requireNonEmptyString("branch")
	case "commit":
		if err := requireNonEmptyString("sha"); err != nil {
			return err
		}
		if title, exists := target["title"]; exists && title != nil {
			if _, ok := title.(string); !ok {
				return fmt.Errorf("review/start.target.title 必须是字符串或 null")
			}
		}
		return nil
	case "custom":
		// custom 等价于一段自由提示词，会绕过 turn/start 对沙盒和审批参数的统一改写。
		return fmt.Errorf("review/start.target.type 不允许远程使用：custom")
	default:
		return fmt.Errorf("review/start.target.type 不支持：%s", targetType)
	}
}

func sanitizedGatewayReviewStartParams(params map[string]any) map[string]any {
	target, _ := params["target"].(map[string]any)
	targetType, _ := gatewayStringParam(target, "type")
	safeTarget := map[string]any{"type": targetType}
	switch targetType {
	case "baseBranch":
		copyGatewayParam(safeTarget, target, "branch")
	case "commit":
		copyGatewayParam(safeTarget, target, "sha")
		copyGatewayParam(safeTarget, target, "title")
	}
	return map[string]any{
		"threadId": params["threadId"],
		"target":   safeTarget,
		// 强制 inline，确保响应不会产生一个尚未进入 gateway 授权缓存的新 thread。
		"delivery": "inline",
	}
}

func sanitizedGatewayThreadTurnsListParams(runtimeID string, params map[string]any) map[string]any {
	safe := copyGatewayParams(params, "threadId", "cursor", "sortDirection", "itemsView")
	limit := int64(appServerGatewayThreadTurnsDefaultLimit)
	if value, ok := params["limit"]; ok && value != nil {
		if parsed, parsedOK := gatewayJSONNumberInt64(value); parsedOK {
			limit = parsed
		}
	}
	if limit > appServerGatewayThreadTurnsMaxLimit {
		limit = appServerGatewayThreadTurnsMaxLimit
	}
	if itemsView, ok := gatewayStringParam(params, "itemsView"); ok && itemsView == "full" && limit > appServerGatewayThreadTurnsFullMaxLimit {
		// full turn item 可能包含大量消息内容；移动端默认只拿小页，避免一次把完整历史打到 iPad。
		limit = appServerGatewayThreadTurnsFullMaxLimit
	}
	safe["limit"] = limit
	if normalizeAppServerRuntimeID(runtimeID) == "claude" {
		// 本网关会转发 thread/items/list，Claude bridge（0.2.9 起）见到这个字段才按 summary
		// 裁掉工具过程。字段由网关写入、不透传客户端同名参数；旧网关不写，bridge 就回完整
		// item，裁掉的内容不会无处补齐。旧 bridge 忽略未知字段。
		safe["itemsListAvailable"] = true
	}
	return safe
}

func sanitizedGatewayThreadListParams(runtimeID string, params map[string]any) map[string]any {
	keys := []string{"cwd", "limit", "cursor", "sortKey", "sortDirection", "sourceKinds", "archived", "useStateDbOnly"}
	spec, _ := appServerRuntimeSpecFor(runtimeID)
	if spec.ID == appServerRuntimeCodexID && params["mimiAppServerOnly"] == true {
		keys = append(keys, "includedThreadIds")
	}
	search := agyGlobalThreadListSearchTerm(runtimeID, params) != ""
	if spec.ThreadListSearch && !search {
		keys = append(keys, "searchTerm")
	}
	if spec.ID == appServerRuntimeClaudeID {
		keys = append(keys, "refreshHistory")
	}
	safe := copyGatewayParams(params, keys...)
	if search {
		// 内部扫描使用固定页长，客户端 limit 只限制最终授权命中。
		delete(safe, "cwd")
		safe["limit"] = appServerGatewayThreadListMaxLimit
	}
	return safe
}

func sanitizedGatewayThreadSearchParams(params map[string]any) map[string]any {
	// searchTerm 是唯一必填字段，统一 trim；其余只重建 0.147.0 schema 中的字段，
	// 未知字段一律丢弃，避免未来/恶意 JSON 绕过 gateway 的显式策略边界。
	safe := copyGatewayParams(params, "cursor", "limit", "sortDirection", "sortKey", "archived", "sourceKinds")
	if searchTerm, ok := params["searchTerm"].(string); ok {
		safe["searchTerm"] = strings.TrimSpace(searchTerm)
	}
	return safe
}

func validateGatewayThreadSearchParams(params map[string]any) error {
	rawSearchTerm, ok := params["searchTerm"]
	if !ok {
		return fmt.Errorf("thread/search.searchTerm 不能为空")
	}
	searchTerm, ok := rawSearchTerm.(string)
	if !ok || strings.TrimSpace(searchTerm) == "" {
		return fmt.Errorf("thread/search.searchTerm 必须是非空字符串")
	}
	if len(strings.TrimSpace(searchTerm)) > appServerGatewayThreadSearchTermMaxBytes {
		return fmt.Errorf("thread/search.searchTerm 不能超过 %d bytes", appServerGatewayThreadSearchTermMaxBytes)
	}
	if value, ok := params["limit"]; ok {
		if value != nil {
			limit, parsed := gatewayJSONNumberInt64(value)
			if !parsed || limit < 0 {
				return fmt.Errorf("thread/search.limit 必须是非负整数")
			}
		}
		if gatewayJSONNumberGreaterThan(value, appServerGatewayThreadSearchMaxLimit) {
			return fmt.Errorf("thread/search.limit 不能超过 %d", appServerGatewayThreadSearchMaxLimit)
		}
	}
	if value, ok := params["cursor"]; ok && value != nil {
		if _, ok := value.(string); !ok {
			return fmt.Errorf("thread/search.cursor 必须是字符串")
		}
	}
	if value, ok := params["sortDirection"]; ok && value != nil {
		sortDirection, ok := value.(string)
		if !ok {
			return fmt.Errorf("thread/search.sortDirection 必须是字符串")
		}
		switch sortDirection {
		case "asc", "desc":
		default:
			return fmt.Errorf("thread/search.sortDirection 不支持：%s", sortDirection)
		}
	}
	if value, ok := params["sortKey"]; ok && value != nil {
		sortKey, ok := value.(string)
		if !ok {
			return fmt.Errorf("thread/search.sortKey 必须是字符串")
		}
		switch sortKey {
		case "created_at", "updated_at", "recency_at":
		default:
			return fmt.Errorf("thread/search.sortKey 不支持：%s", sortKey)
		}
	}
	if value, ok := params["archived"]; ok && value != nil {
		if _, ok := value.(bool); !ok {
			return fmt.Errorf("thread/search.archived 必须是布尔值")
		}
	}
	if value, ok := params["sourceKinds"]; ok && value != nil {
		sourceKinds, ok := value.([]any)
		if !ok {
			return fmt.Errorf("thread/search.sourceKinds 必须是字符串数组")
		}
		allowed := map[string]struct{}{
			"cli": {}, "vscode": {}, "exec": {}, "appServer": {}, "subAgent": {},
			"subAgentReview": {}, "subAgentCompact": {}, "subAgentThreadSpawn": {}, "subAgentOther": {}, "unknown": {},
		}
		for _, value := range sourceKinds {
			sourceKind, ok := value.(string)
			if !ok {
				return fmt.Errorf("thread/search.sourceKinds 必须是字符串数组")
			}
			if _, ok := allowed[sourceKind]; !ok {
				return fmt.Errorf("thread/search.sourceKinds 不支持：%s", sourceKind)
			}
		}
	}
	return nil
}

func validateGatewayGoalSetParams(params map[string]any) error {
	if value, ok := params["objective"]; ok {
		if value != nil {
			text, ok := value.(string)
			if !ok || strings.TrimSpace(text) == "" {
				return fmt.Errorf("thread/goal/set.objective 必须是非空字符串")
			}
		}
	}
	if value, ok := params["status"]; ok {
		if value != nil {
			status, ok := value.(string)
			if !ok {
				return fmt.Errorf("thread/goal/set.status 必须是字符串")
			}
			switch status {
			case "active", "paused", "blocked", "usageLimited", "budgetLimited", "complete":
			default:
				return fmt.Errorf("thread/goal/set.status 不支持：%s", status)
			}
		}
	}
	if value, ok := params["tokenBudget"]; ok {
		if value != nil && !gatewayPositiveJSONNumber(value) {
			return fmt.Errorf("thread/goal/set.tokenBudget 必须是正数")
		}
	}
	if value, ok := params["token_budget"]; ok {
		if value != nil && !gatewayPositiveJSONNumber(value) {
			return fmt.Errorf("thread/goal/set.token_budget 必须是正数")
		}
	}
	return nil
}

func validateGatewayThreadListParams(params map[string]any) error {
	if value, ok := params["limit"]; ok {
		if value != nil && !gatewayPositiveJSONNumber(value) {
			return fmt.Errorf("thread/list.limit 必须是正整数")
		}
		if gatewayJSONNumberGreaterThan(value, appServerGatewayThreadListMaxLimit) {
			return fmt.Errorf("thread/list.limit 不能超过 %d", appServerGatewayThreadListMaxLimit)
		}
	}
	if value, ok := params["cursor"]; ok && value != nil {
		if text, ok := value.(string); !ok || strings.TrimSpace(text) == "" {
			return fmt.Errorf("thread/list.cursor 必须是非空字符串")
		}
	}
	if value, ok := params["sortKey"]; ok && value != nil {
		text, ok := value.(string)
		if !ok {
			return fmt.Errorf("thread/list.sortKey 必须是字符串")
		}
		switch strings.TrimSpace(text) {
		case "updated_at", "recency_at":
		default:
			return fmt.Errorf("thread/list.sortKey 不支持：%s", text)
		}
	}
	if value, ok := params["sortDirection"]; ok && value != nil {
		text, ok := value.(string)
		if !ok {
			return fmt.Errorf("thread/list.sortDirection 必须是字符串")
		}
		direction := strings.TrimSpace(text)
		if direction != "desc" && direction != "asc" {
			return fmt.Errorf("thread/list.sortDirection 不支持：%s", text)
		}
	}
	if value, ok := params["sourceKinds"]; ok && value != nil {
		sourceKinds, ok := value.([]any)
		if !ok {
			return fmt.Errorf("thread/list.sourceKinds 必须是字符串数组")
		}
		// 全局发现只需要用户交互会话和 Codex 派发的子 Agent。拒绝 exec/unknown
		// 等内部来源，避免把新的上游来源类型静默扩大到移动端可见范围。
		allowed := map[string]struct{}{
			"cli": {}, "vscode": {}, "appServer": {}, "subAgent": {},
		}
		for _, value := range sourceKinds {
			sourceKind, ok := value.(string)
			if !ok {
				return fmt.Errorf("thread/list.sourceKinds 必须是字符串数组")
			}
			if _, ok := allowed[sourceKind]; !ok {
				return fmt.Errorf("thread/list.sourceKinds 不支持：%s", sourceKind)
			}
		}
	}
	if value, ok := params["archived"]; ok && value != nil {
		archived, ok := value.(bool)
		if !ok {
			return fmt.Errorf("thread/list.archived 必须是布尔值")
		}
		if archived {
			return fmt.Errorf("thread/list.archived 只允许 false")
		}
	}
	if value, ok := params["useStateDbOnly"]; ok && value != nil {
		if _, ok := value.(bool); !ok {
			return fmt.Errorf("thread/list.useStateDbOnly 必须是布尔值")
		}
	}
	refreshHistory := false
	if value, ok := params["refreshHistory"]; ok && value != nil {
		var valid bool
		refreshHistory, valid = value.(bool)
		if !valid {
			return fmt.Errorf("thread/list.refreshHistory 必须是布尔值")
		}
	}
	if refreshHistory {
		// 运行期扫描只能绑定首屏显式刷新；cursor 分页和 State DB 快速路径继续保持纯索引读取。
		if cursor, ok := params["cursor"]; ok && cursor != nil {
			return fmt.Errorf("thread/list.refreshHistory 只允许用于首屏")
		}
		if useStateDBOnly, ok := params["useStateDbOnly"].(bool); ok && useStateDBOnly {
			return fmt.Errorf("thread/list.refreshHistory 不能与 useStateDbOnly=true 同时使用")
		}
	}
	return nil
}

func validateGatewayThreadListSearchTerm(runtimeID string, params map[string]any) error {
	if params["searchTerm"] == nil {
		return nil
	}
	spec, _ := appServerRuntimeSpecFor(runtimeID)
	var term string
	if spec.ThreadListSearch {
		term = adapterThreadListSearchTerm(params)
	} else {
		term = gatewayOptionalStringParam(params, "searchTerm")
	}
	if term == "" {
		return fmt.Errorf("thread/list.searchTerm 必须是非空字符串")
	}
	// 与 thread/search 共用上限，在小写转换前按取词后的字节数校验。
	if len(term) > appServerGatewayThreadSearchTermMaxBytes {
		return fmt.Errorf("thread/list.searchTerm 不能超过 %d bytes", appServerGatewayThreadSearchTermMaxBytes)
	}
	return nil
}

func validateGatewayThreadResumeParams(params map[string]any) error {
	value, ok := params["initialTurnsPage"]
	if !ok || value == nil {
		return nil
	}
	page, ok := value.(map[string]any)
	if !ok {
		return fmt.Errorf("thread/resume.initialTurnsPage 必须是对象")
	}
	if value, ok := page["limit"]; ok {
		if value != nil && !gatewayPositiveJSONNumber(value) {
			return fmt.Errorf("thread/resume.initialTurnsPage.limit 必须是正整数")
		}
		if gatewayJSONNumberGreaterThan(value, appServerGatewayInitialTurnsMaxLimit) {
			return fmt.Errorf("thread/resume.initialTurnsPage.limit 不能超过 %d", appServerGatewayInitialTurnsMaxLimit)
		}
	}
	if value, ok := page["sortDirection"]; ok && value != nil {
		text, ok := value.(string)
		if !ok || strings.TrimSpace(text) != "desc" {
			return fmt.Errorf("thread/resume.initialTurnsPage.sortDirection 只支持 desc")
		}
	}
	if value, ok := page["itemsView"]; ok && value != nil {
		text, ok := value.(string)
		if !ok {
			return fmt.Errorf("thread/resume.initialTurnsPage.itemsView 必须是字符串")
		}
		switch strings.TrimSpace(text) {
		case "summary", "full":
		default:
			return fmt.Errorf("thread/resume.initialTurnsPage.itemsView 只支持 summary/full")
		}
	}
	return nil
}

func validateGatewayThreadTurnsListParams(runtimeID string, params map[string]any) error {
	if value, ok := params["limit"]; ok {
		if value != nil && !gatewayPositiveJSONNumber(value) {
			return fmt.Errorf("thread/turns/list.limit 必须是正整数")
		}
		if gatewayJSONNumberGreaterThan(value, appServerGatewayThreadTurnsMaxLimit) {
			return fmt.Errorf("thread/turns/list.limit 不能超过 %d", appServerGatewayThreadTurnsMaxLimit)
		}
	}
	if value, ok := params["cursor"]; ok && value != nil {
		if text, ok := value.(string); !ok || strings.TrimSpace(text) == "" {
			return fmt.Errorf("thread/turns/list.cursor 必须是非空字符串")
		}
	}
	if value, ok := params["sortDirection"]; ok && value != nil {
		text, ok := value.(string)
		if !ok {
			return fmt.Errorf("thread/turns/list.sortDirection 必须是字符串")
		}
		switch strings.TrimSpace(text) {
		case "asc", "desc":
		default:
			return fmt.Errorf("thread/turns/list.sortDirection 不支持：%s", text)
		}
	}
	if value, ok := params["itemsView"]; ok && value != nil {
		text, ok := value.(string)
		if !ok {
			return fmt.Errorf("thread/turns/list.itemsView 必须是字符串")
		}
		switch strings.TrimSpace(text) {
		case "notLoaded", "summary", "full":
		default:
			return fmt.Errorf("thread/turns/list.itemsView 不支持：%s", text)
		}
	}
	return nil
}

func gatewayPositiveJSONNumber(value any) bool {
	switch typed := value.(type) {
	case json.Number:
		number, err := typed.Int64()
		return err == nil && number > 0
	case float64:
		return typed > 0 && typed == float64(int64(typed))
	case int:
		return typed > 0
	case int64:
		return typed > 0
	default:
		return false
	}
}

func gatewayJSONNumberGreaterThan(value any, max int64) bool {
	switch typed := value.(type) {
	case json.Number:
		number, err := typed.Int64()
		return err == nil && number > max
	case float64:
		return typed > float64(max)
	case int:
		return int64(typed) > max
	case int64:
		return typed > max
	default:
		return false
	}
}

func gatewayJSONNumberInt64(value any) (int64, bool) {
	switch typed := value.(type) {
	case json.Number:
		number, err := typed.Int64()
		return number, err == nil
	case float64:
		if typed != float64(int64(typed)) {
			return 0, false
		}
		return int64(typed), true
	case int:
		return int64(typed), true
	case int64:
		return typed, true
	default:
		return 0, false
	}
}

func sanitizedGatewayInitializeParams(params map[string]any) map[string]any {
	safe := map[string]any{}
	if clientInfo, ok := params["clientInfo"].(map[string]any); ok {
		sanitizedClientInfo := copyGatewayStringParams(clientInfo, "name", "title", "version")
		if len(sanitizedClientInfo) > 0 {
			safe["clientInfo"] = sanitizedClientInfo
		}
	}
	if capabilities, ok := params["capabilities"].(map[string]any); ok {
		sanitizedCapabilities := copyGatewayBoolParams(capabilities, "experimentalApi", "requestAttestation")
		if len(sanitizedCapabilities) > 0 {
			safe["capabilities"] = sanitizedCapabilities
		}
	}
	return safe
}

func sanitizedGatewayThreadParams(runtimeID string, method string, params map[string]any) map[string]any {
	safe := copyGatewayParams(params, "cwd", "serviceTier", "personality")
	if proposal, _ := gatewayMimiTaskProposalParam(runtimeID, method, params); proposal != nil {
		safe["mimiTaskProposal"] = map[string]any{
			"id": proposal.id, "parentThreadId": proposal.parentThreadID,
		}
	}
	if method == "thread/resume" || method == "thread/fork" {
		copyGatewayParam(safe, params, "threadId")
	}
	if method == "thread/fork" {
		copyGatewayParam(safe, params, "lastTurnId")
		if threadSource, ok := gatewayStringParam(params, "threadSource"); ok && len(threadSource) <= 64 {
			// fork 没有新用户消息，必须保留调用方声明的来源。否则超时后
			// 留下的持久化线程会退化成无来源空会话，刷新列表也无法识别。
			safe["threadSource"] = threadSource
		}
	}
	if method == "thread/resume" || method == "thread/fork" {
		safe["excludeTurns"] = true
	}
	if method == "thread/resume" {
		if page, ok := params["initialTurnsPage"].(map[string]any); ok {
			safe["initialTurnsPage"] = sanitizedGatewayInitialTurnsPage(page)
		}
	}
	if method == "thread/start" && runtimeID == "codex" {
		if dynamicTools, ok := canonicalMimiTaskDynamicTools(params["dynamicTools"]); ok {
			safe["dynamicTools"] = dynamicTools
		}
	}
	workspaceWrite := false
	fullAccess := false
	preserveSettings := (method == "thread/resume" || method == "thread/fork") && gatewayPreservesThreadPermissionSettings(params)
	// 被动恢复只建立订阅；明确继承权限的 fork 只复制 Thread。两者都不改写权限或审批设置。
	// 用户明确修改设置时应单独调用 thread/settings/update。
	if !preserveSettings {
		if runtimeID == "codex" {
			if profileID, ok := gatewayPermissionProfileID(params["permissions"]); ok {
				safe["permissions"] = profileID
				fullAccess = strings.EqualFold(strings.TrimSpace(profileID), ":danger-full-access")
			} else {
				safe["sandbox"] = sanitizedGatewayThreadSandbox(runtimeID, params)
				workspaceWrite = normalizePolicyValue(safe["sandbox"].(string)) == "workspacewrite"
				requestedSandbox, requestedSandboxOK := gatewayStringParam(params, "sandbox")
				fullAccess = requestedSandboxOK && normalizePolicyValue(requestedSandbox) == "dangerfullaccess"
			}
		} else {
			safe["sandbox"] = sanitizedGatewayThreadSandbox(runtimeID, params)
			workspaceWrite = normalizePolicyValue(safe["sandbox"].(string)) == "workspacewrite"
			fullAccess = normalizePolicyValue(safe["sandbox"].(string)) == "dangerfullaccess"
		}
		safe["approvalPolicy"], safe["approvalsReviewer"] = sanitizedGatewayApproval(params, workspaceWrite, fullAccess)
	}
	return safe
}
