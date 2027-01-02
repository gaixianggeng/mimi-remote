package httpapi

import (
	"encoding/json"
	"os"
	"strings"

	"github.com/gaixianggeng/mimi-remote/internal/claudebridge"
)

const (
	claudeHandoffPrepare = "thread/handoff/prepare"
	claudeHandoffFinish  = "thread/handoff/finish"
)

func isClaudeHandoff(method string) bool {
	return method == claudeHandoffPrepare || method == claudeHandoffFinish
}

// 两个方法必须由同一 SDK 适配器显式声明，不能从旧 bridge 版本推断。
func (p appServerBridgeProbe) supportsClaudeHandoff() bool {
	return p.Healthy && p.Adapter != nil &&
		p.Adapter.Supports(claudeHandoffPrepare) && p.Adapter.Supports(claudeHandoffFinish)
}

type claudeHandoffError struct {
	reason  string
	message string
}

func (e *claudeHandoffError) Error() string { return e.message }

func (p *appServerGatewayPolicy) validateClaudeHandoff(method string, params map[string]any) error {
	threadID, _ := params["threadId"].(string)
	if !claudebridge.ValidHandoffUUID(threadID) {
		return &claudeHandoffError{"invalid_handoff", "Claude 会话 ID 必须是有效的 UUID。"}
	}
	// 普通读取可从全局缓存恢复。交接只接受本连接已核验的授权，还要叠加跨连接的新限制。
	p.mu.Lock()
	local, known := p.allowedThreads[threadID]
	p.mu.Unlock()
	thread, ok := p.allowedThread(threadID)
	if !known || !ok || local.runtimeID != appServerRuntimeClaudeID || thread.runtimeID != appServerRuntimeClaudeID ||
		local.scopeID != thread.scopeID || local.cwd != thread.cwd {
		return &claudeHandoffError{"handoff_unauthorized", "请先在当前连接重新读取 Claude 会话。"}
	}
	scope, inScope := p.router.gatewayScopeForPath(thread.cwd)
	if !inScope || scope.id != thread.scopeID || scope.realPath != thread.cwd || thread.cwdMissing || local.cwdMissing {
		return &claudeHandoffError{"cwd_unavailable", "原工作目录已移动、删除或不在当前授权范围内。"}
	}
	if info, err := os.Stat(scope.realPath); err != nil || !info.IsDir() {
		return &claudeHandoffError{"cwd_unavailable", "原工作目录不可用。"}
	}
	if thread.readOnly || thread.pushSeededOnly || local.readOnly || local.pushSeededOnly {
		return &claudeHandoffError{"read_only", "只读会话不能交接，请重新读取会话并检查权限。"}
	}
	if method == claudeHandoffFinish {
		// 桌面或终端接手后 directInput 会变为 false。finish 只释放本连接的保留，
		// 不申请写权限；适配器按连接、会话和 handoffId 共同确认归属。
		handoffID, _ := params["handoffId"].(string)
		if !claudebridge.ValidHandoffUUID(handoffID) {
			return &claudeHandoffError{"invalid_handoff", "交接标识无效。"}
		}
		return nil
	}
	if !thread.directInputKnown || !local.directInputKnown {
		return &claudeHandoffError{"read_only", "尚未确认 Claude 会话可写，请刷新后重试。"}
	}
	if !thread.canAcceptDirectInput || !local.canAcceptDirectInput || thread.explicitDirectInputDenied || local.explicitDirectInputDenied {
		return &claudeHandoffError{"held_elsewhere", "其他进程正在使用这个 Claude 会话，请先在相应窗口结束会话。"}
	}
	revision, _ := params["revision"].(string)
	target, _ := params["target"].(string)
	if !claudebridge.ValidHandoffUUID(revision) || (target != "terminal" && target != "desktop") {
		return &claudeHandoffError{"invalid_handoff", "交接版本或打开目标无效，请刷新后重试。"}
	}
	if value, present := params["turnId"]; present {
		turnID, ok := value.(string)
		if !ok || turnID == "" || len(turnID) > 256 || turnID != strings.TrimSpace(turnID) || strings.ContainsAny(turnID, "\x00\r\n") {
			return &claudeHandoffError{"invalid_handoff", "待中断的回合标识无效。"}
		}
	}
	params["cwd"] = thread.cwd
	return nil
}

// 全局发现只暴露枚举与布尔值，避免把任意配置内容或交接版本投影到列表。
func copyClaudeHandoffSummary(dst map[string]any, fields map[string]json.RawMessage) {
	var provider string
	if json.Unmarshal(fields["claudeProvider"], &provider) == nil {
		switch provider {
		case "officialCandidate", "customEndpoint", "thirdPartyProvider", "unknown":
			dst["claudeProvider"] = provider
		}
	}
	var visible *bool
	if json.Unmarshal(fields["claudeDesktopHistoryVisible"], &visible) == nil && visible != nil {
		dst["claudeDesktopHistoryVisible"] = *visible
	}
}
