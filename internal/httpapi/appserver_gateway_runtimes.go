package httpapi

import (
	"sort"
	"strings"
	"unicode"

	"golang.org/x/text/cases"
	"golang.org/x/text/language"
)

// 本文件是 agentd 对 app-server runtime 的显式能力登记表，是方法白名单与权限声明的唯一来源。
//
// 设计约束：runtime 的方法边界必须逐条声明，不允许因为“认不出来”而继承 Codex 的方法全集。
// 改造前 appServerAllowedMethodsForRuntime 对未知 runtime 返回 Codex 方法表，任何拼错或伪造的
// runtime 参数都能直接拿到 Codex 的全部写方法；现在未登记的 runtime 一律拒绝，
// 新增 runtime 必须显式登记，否则拿不到任何正向方法。
//
// 边界之外的入站语义（appServerGatewayPolicy.enforcesInboundThreadAuthorization、内联图片改写、
// 反向 RPC 白名单 appServerAllowedServerRequestMethods）是各自独立的产品决定，不由本表隐式改变。
// 新增 runtime 时仍必须在那些位置显式登记，见各处的说明注释。

const (
	appServerRuntimeCodexID  = "codex"
	appServerRuntimeClaudeID = "claude"
	appServerRuntimeAgyID    = "agy"
	appServerRuntimePiID     = "pi"
)

// appServerRuntimeSpec 描述一条 runtime 的能力边界。
type appServerRuntimeSpec struct {
	// ID 是规范化后的标识，同时也是网关 ?runtime= 查询参数使用的取值。
	ID string
	// Aliases 是除 ID 外还能被接受的原始写法，全部小写。
	Aliases []string
	// Methods 是允许移动端发起的正向方法集合。未登记的方法一律拒绝。
	Methods map[string]struct{}
	// ServerRequestMethods 是该 runtime 允许回流的反向 RPC 集合。
	// 为 nil 表示沿用共享白名单 appServerAllowedServerRequestMethods（codex/claude 现状）；
	// 非 nil 表示该 runtime 用更窄的集合，不能继承共享白名单里的其它入口。
	ServerRequestMethods map[string]struct{}
	// Capabilities 是该 runtime 对外声明的基础能力，调用方仍可按实际探测结果下调。
	Capabilities appServerChannelCapability
	// Policy 是该 runtime 的权限语义声明。
	Policy appServerChannelPolicy
	// Experimental 标记尚未承诺稳定兼容的 runtime。
	Experimental bool
	// UsesAdapterSandbox 表示该 runtime 经本地常驻适配器承载，sandboxPolicy 按适配器契约归一化。
	UsesAdapterSandbox bool
	// ThreadListSearch 表示 runtime 支持 thread/list 的 searchTerm。
	ThreadListSearch bool
}

// appServerRuntimeSpecs 按规范化 ID 登记所有可用 runtime。
var appServerRuntimeSpecs = map[string]appServerRuntimeSpec{
	appServerRuntimePiID: {
		ID: appServerRuntimePiID,
		Methods: map[string]struct{}{
			"initialize": {}, "initialized": {}, "model/list": {},
			"thread/list": {}, "thread/start": {},
			"thread/resume": {}, "thread/read": {}, "thread/turns/list": {}, "thread/items/list": {},
			"turn/start": {}, "turn/steer": {}, "turn/interrupt": {},
		},
		ServerRequestMethods: map[string]struct{}{},
		Capabilities:         appServerChannelCapability{Streaming: true, History: true, GlobalListPageDispositionV1: true},
		Policy: appServerChannelPolicy{
			ApprovalPolicies: []string{"never"},
			SandboxModes:     []string{"danger-full-access"},
			CWDScope:         "agentd_allowlist",
		},
		Experimental: true, UsesAdapterSandbox: true, ThreadListSearch: true,
	},
	appServerRuntimeCodexID: {
		ID:      appServerRuntimeCodexID,
		Aliases: []string{"openai", "codex_app_server", "codex-app-server"},
		Methods: appServerAllowedMethods,
		Capabilities: appServerChannelCapability{
			PreserveThreadPermissions:   true,
			Streaming:                   true,
			History:                     true,
			ApprovalRequests:            true,
			FileDiffs:                   true,
			Goals:                       true,
			Archive:                     true,
			Fork:                        true,
			Rename:                      true,
			Compact:                     true,
			Review:                      true,
			RateLimits:                  true,
			GlobalListPageDispositionV1: true,
		},
		Policy: appServerChannelPolicy{
			// Codex 侧 never 与 danger-full-access 是一组：完全访问必须免审批，
			// 否则危险档位会被审批卡住（#496）。
			ApprovalPolicies: []string{"on-request", "never"},
			SandboxModes:     []string{"read-only", "workspace-write", "danger-full-access"},
			NetworkAccess:    false,
			CWDScope:         "agentd_allowlist",
		},
	},
	appServerRuntimeClaudeID: {
		ID:      appServerRuntimeClaudeID,
		Aliases: []string{"anthropic", "claude_code", "claude-code", "claude_code_bridge", "claude-code-bridge"},
		Methods: appServerClaudeAllowedMethods,
		Capabilities: appServerChannelCapability{
			Streaming:        true,
			History:          true,
			ApprovalRequests: true,
			FileDiffs:        true,
			// RateLimits 由 bridge 探测结果决定，这里只是默认关闭的基线。
			RateLimits:                  false,
			GlobalListPageDispositionV1: true,
		},
		Policy: appServerChannelPolicy{
			ApprovalPolicies: []string{"on-request"},
			SandboxModes:     []string{"read-only", "workspace-write"},
			NetworkAccess:    false,
			CWDScope:         "agentd_allowlist",
		},
		Experimental:       true,
		UsesAdapterSandbox: true,
		ThreadListSearch:   true,
	},
	appServerRuntimeAgyID: {
		ID:      appServerRuntimeAgyID,
		Aliases: []string{"antigravity", "antigravity_cli", "antigravity-cli", "agy_cli", "agy-cli"},
		Methods: appServerAgyAllowedMethods,
		Capabilities: appServerChannelCapability{
			Streaming:                   true,
			History:                     true,
			ApprovalRequests:            true,
			FileDiffs:                   true,
			Rename:                      true,
			RateLimits:                  false,
			GlobalListPageDispositionV1: true,
		},
		Policy: appServerChannelPolicy{
			ApprovalPolicies: []string{"on-request"},
			SandboxModes:     []string{"read-only", "workspace-write"},
			NetworkAccess:    false,
			CWDScope:         "agentd_allowlist",
		},
		Experimental:       true,
		UsesAdapterSandbox: true,
		ThreadListSearch:   true,
	},
}

func appServerRuntimeSpecFor(runtimeID string) (appServerRuntimeSpec, bool) {
	spec, ok := appServerRuntimeSpecs[normalizeAppServerRuntimeID(runtimeID)]
	return spec, ok
}

// appServerRuntimeRegistered 供配置校验与诊断复用，避免各处重复维护 runtime 名称表。
func appServerRuntimeRegistered(runtimeID string) bool {
	_, ok := appServerRuntimeSpecFor(runtimeID)
	return ok
}

func appServerRuntimeUsesAdapterSandbox(runtimeID string) bool {
	spec, ok := appServerRuntimeSpecFor(runtimeID)
	return ok && spec.UsesAdapterSandbox
}

func appServerRuntimeIDs() []string {
	ids := make([]string, 0, len(appServerRuntimeSpecs))
	for id := range appServerRuntimeSpecs {
		ids = append(ids, id)
	}
	// 保持稳定顺序，便于配置报错与日志比对。
	sort.Strings(ids)
	return ids
}

func normalizeAppServerRuntimeID(raw string) string {
	value := strings.TrimSpace(strings.ToLower(raw))
	if value == "" {
		return appServerRuntimeCodexID
	}
	if _, ok := appServerRuntimeSpecs[value]; ok {
		return value
	}
	for id, spec := range appServerRuntimeSpecs {
		for _, alias := range spec.Aliases {
			if value == strings.ToLower(strings.TrimSpace(alias)) {
				return id
			}
		}
	}
	return value
}

func adapterThreadListSearchTerm(params map[string]any) string {
	text, _ := params["searchTerm"].(string)
	// JavaScript trim 包含 BOM，但保留 U+0085；先按原始字符串取词。
	return strings.TrimFunc(text, func(char rune) bool {
		return char == '\uFEFF' || (char != '\u0085' && unicode.IsSpace(char))
	})
}

func agyGlobalThreadListSearchTerm(runtimeID string, params map[string]any) string {
	if normalizeAppServerRuntimeID(runtimeID) != appServerRuntimeAgyID || params["cwd"] != nil {
		return ""
	}
	return adapterThreadListSearchTerm(params)
}

func adapterThreadListSearchLower(text string) string {
	// 与适配器 toLowerCase 一致，保留上下文相关及可能扩展为多个码点的小写转换。
	return cases.Lower(language.Und).String(text)
}

func agyThreadListUsesSearchTransaction(runtimeID string, params map[string]any) bool {
	_, scoped := gatewayStringParam(params, "cwd")
	// 普通单目录列表保留同仓 worktree 授权。数组和格式非法的 cwd 仍走逐项校验。
	return normalizeAppServerRuntimeID(runtimeID) == appServerRuntimeAgyID &&
		(adapterThreadListSearchTerm(params) != "" || (params["cwd"] != nil && !scoped))
}
