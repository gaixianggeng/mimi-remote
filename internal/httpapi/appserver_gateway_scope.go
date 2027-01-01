package httpapi

import (
	"encoding/json"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/gorilla/websocket"
	_ "golang.org/x/image/webp"

	"github.com/gaixianggeng/mimi-remote/internal/claudebridge"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

const (
	gatewayLocalImageMaxBytes             int64 = 20 << 20
	gatewayLocalImageMaxPixels            int64 = 50_000_000
	gatewayReleaseWriterWhenIdleParam           = "mimiReleaseWriterWhenIdle"
	gatewayPreserveThreadPermissionsParam       = "mimiPreserveThreadPermissions"
)

func (r *Router) supportsCodexIdleRelease() bool {
	return strings.EqualFold(strings.TrimSpace(r.cfg.AppServer.Transport), "local") &&
		strings.TrimSpace(r.cfg.AppServer.SharedCodexHome) == ""
}

func (r *Router) validateGatewayPolicyParams(runtimeID string, method string, params map[string]any) (appServerGatewayValidatedParams, error) {
	validated := appServerGatewayValidatedParams{}
	claudeSkillList := runtimeID == appServerRuntimeClaudeID && method == "skills/list"
	committedPendingUse := false
	defer func() {
		if !committedPendingUse {
			r.releaseManagedWorktreePendingUse(validated.pendingManagedWorktreePath)
		}
	}()
	if value, exists := params[gatewayReleaseWriterWhenIdleParam]; exists {
		optIn, _ := value.(bool)
		if !optIn || runtimeID != appServerRuntimeCodexID || !r.supportsCodexIdleRelease() ||
			(method != "thread/start" && method != "thread/resume") {
			return validated, fmt.Errorf("%s 仅允许本机 Codex thread/start 或 thread/resume 使用 true", gatewayReleaseWriterWhenIdleParam)
		}
		validated.releaseWriterWhenIdle = true
	}
	if value, exists := params[gatewayPreserveThreadPermissionsParam]; exists {
		preserve, ok := value.(bool)
		allowedCodex := runtimeID == appServerRuntimeCodexID && (method == "thread/resume" || method == "thread/fork" || method == "turn/start")
		allowedAgy := runtimeID == appServerRuntimeAgyID && (method == "thread/resume" || method == "turn/start")
		if !ok || !preserve || (!allowedCodex && !allowedAgy) {
			return validated, fmt.Errorf("%s 只允许 Codex thread/resume、thread/fork、turn/start 或 Antigravity thread/resume、turn/start 使用 true", gatewayPreserveThreadPermissionsParam)
		}
		if allowedAgy {
			if probe := r.agyAdapterProbeSnapshot(); !probe.preserveThreadPermissionsAvailable() {
				return validated, fmt.Errorf("当前 Antigravity 适配器尚不支持沿用已有会话权限")
			}
		}
		for _, key := range []string{"approvalPolicy", "approvalsReviewer", "permissions", "sandbox", "sandboxPolicy"} {
			if override, present := params[key]; present && override != nil {
				return validated, fmt.Errorf("%s 不能与 %s 同时发送", gatewayPreserveThreadPermissionsParam, key)
			}
		}
	}
	if runtimeID == appServerRuntimeAgyID && method == "thread/fork" {
		if !r.agyAdapterProbeSnapshot().forkAvailable() {
			return validated, fmt.Errorf("当前 Antigravity CLI 或适配器不支持复制会话")
		}
		for _, key := range []string{"lastTurnId", "forkPoint", "cursor"} {
			if _, exists := params[key]; exists {
				return validated, fmt.Errorf("Antigravity 仅支持复制完整会话")
			}
		}
		if gatewayAllowsNoApproval(runtimeID, method, params) {
			return validated, fmt.Errorf("Antigravity 副本默认重新询问权限")
		}
	}
	if value, exists := params["lastTurnId"]; method == "thread/fork" && exists {
		if text, ok := value.(string); !ok || strings.TrimSpace(text) == "" {
			return validated, fmt.Errorf("thread/fork.lastTurnId 必须是非空字符串")
		}
	}
	if hasApprovalPolicyNever(params["config"]) {
		return validated, fmt.Errorf("approvalPolicy=never 不允许通过 config 使用")
	}
	if hasApprovalPolicyNever(params) && !gatewayAllowsNoApproval(runtimeID, method, params) {
		return validated, fmt.Errorf("approvalPolicy=never 只允许显式完全访问使用")
	}
	if hasDangerousConfigSandbox(params["config"]) {
		return validated, fmt.Errorf("dangerFullAccess 不允许通过 config 使用")
	}
	// A Pi turn can originate on the desktop. Require mobile consent even
	// for steering; sanitizedGatewayTurnSteerParams strips it before forwarding.
	if runtimeID == appServerRuntimePiID && (method == "thread/start" || method == "turn/start" || method == "turn/steer") {
		if !gatewayAllowsNoApproval(runtimeID, method, params) || params["approvalPolicy"] != "never" {
			return validated, fmt.Errorf("Pi 仅支持显式完全访问，请确认电脑端的 Pi 工具权限")
		}
	}
	if runtimeID == "claude" && gatewayAllowsNoApproval(runtimeID, method, params) {
		if probe := r.claudeBridgeProbe(); !probe.fullAccessAvailable() {
			if probe.Adapter != nil {
				return validated, fmt.Errorf("当前 Claude 适配器尚不支持完全访问")
			}
			return validated, fmt.Errorf("Claude 完全访问需要 bridge >= %s，请更新 Mimi Remote Mac 或 Claude bridge", claudebridge.FullAccessVersion)
		}
	}
	if runtimeID == appServerRuntimeAgyID && gatewayAllowsNoApproval(runtimeID, method, params) {
		if probe := r.agyAdapterProbeSnapshot(); !probe.fullAccessAvailable() {
			return validated, fmt.Errorf("当前 Antigravity 适配器尚不支持完全访问")
		}
	}
	if hasNetworkAccessEnabled(params) {
		return validated, fmt.Errorf("networkAccess=true 不允许远程使用")
	}
	if permissions, exists := params["permissions"]; exists && permissions != nil {
		if runtimeID != "codex" {
			return validated, fmt.Errorf("permissions 只允许 Codex runtime 使用")
		}
		profileID, ok := gatewayPermissionProfileID(permissions)
		if !ok {
			return validated, fmt.Errorf("permissions 必须是有效的命名权限配置档案 ID")
		}
		_ = profileID
		if sandbox, exists := params["sandbox"]; exists && sandbox != nil {
			return validated, fmt.Errorf("permissions 不能与 sandbox 同时发送")
		}
		if sandboxPolicy, exists := params["sandboxPolicy"]; exists && sandboxPolicy != nil {
			return validated, fmt.Errorf("permissions 不能与 sandboxPolicy 同时发送")
		}
	}
	if value, ok := params["collaborationMode"]; ok {
		if err := validateGatewayCollaborationMode(value); err != nil {
			return validated, err
		}
	}
	if method == "skills/list" {
		cwd, err := gatewaySingleListCWD(params, method)
		if err != nil {
			return validated, err
		}
		scope, ok := r.gatewayScopeForPath(cwd)
		if !ok {
			return validated, fmt.Errorf("skills/list.cwds 必须来自 projects allowlist 或 browse_roots")
		}
		if _, exists := params["forceReload"]; exists {
			if _, ok := gatewayBoolParam(params, "forceReload"); !ok {
				return validated, fmt.Errorf("skills/list.forceReload 必须是布尔值")
			}
		}
		validated.cwd = cwd
		if claudeSkillList {
			// Forward the authorized target, so a client path alias cannot change before the adapter reads it.
			validated.cwd = scope.realPath
		}
		validated.hasCWD = true
		validated.cwdScope = scope
		validated.cwdScopeOK = true
	}
	if method == "slashCommand/list" {
		if err := validateGatewaySlashCommandListParams(params); err != nil {
			return validated, err
		}
	}
	if method == "plugin/installed" {
		cwd, err := gatewaySingleListCWD(params, method)
		if err != nil {
			return validated, err
		}
		scope, ok := r.gatewayScopeForPath(cwd)
		if !ok {
			return validated, fmt.Errorf("plugin/installed.cwds 必须来自 projects allowlist 或 browse_roots")
		}
		if value, exists := params["installSuggestionPluginNames"]; exists && value != nil {
			return validated, fmt.Errorf("plugin/installed.installSuggestionPluginNames 尚未对移动端开放")
		}
		validated.cwd = cwd
		validated.hasCWD = true
		validated.cwdScope = scope
		validated.cwdScopeOK = true
	}
	if method == "permissionProfile/list" {
		if runtimeID != "codex" {
			return validated, fmt.Errorf("permissionProfile/list 只允许 Codex runtime 使用")
		}
		if value, exists := params["limit"]; exists && value != nil {
			limit, ok := gatewayJSONNumberInt64(value)
			if !ok || limit < 0 || limit > 250 {
				return validated, fmt.Errorf("permissionProfile/list.limit 必须是 0 到 250 的整数")
			}
		}
		if value, exists := params["cursor"]; exists && value != nil {
			if cursor, ok := value.(string); !ok || strings.TrimSpace(cursor) == "" || len(cursor) > 2048 {
				return validated, fmt.Errorf("permissionProfile/list.cursor 必须是有效游标")
			}
		}
	}
	if cwd, ok := gatewayStringParam(params, "cwd"); ok && !claudeSkillList {
		scope, pendingManagedPath, scopeOK := r.gatewayScopeForPathWithPendingUse(cwd, gatewayMethodNeedsManagedPendingUse(method))
		if !scopeOK && method == "thread/list" {
			scope, scopeOK = r.gatewayReadOnlyScopeForHistoryPath(cwd)
		}
		if !scopeOK {
			return validated, fmt.Errorf("%s.cwd 必须来自 projects allowlist 或 browse_roots", method)
		}
		validated.cwd = cwd
		validated.hasCWD = true
		validated.cwdScope = scope
		validated.cwdScopeOK = true
		validated.pendingManagedWorktreePath = pendingManagedPath
	}
	// 无 cwd 的 thread/list 仅用于受控全局发现。它的响应必须在
	// observeUpstreamFrame 中逐条完成路径、仓库身份和 capability 裁剪，
	// 不能作为普通“省略 cwd”透传。裁剪只依赖 cwd → 项目 / browse-root /
	// git common-dir 的映射，与 runtime 无关，因此所有已接入 runtime 同等适用。
	allowsControlledGlobalList := method == "thread/list" &&
		(runtimeID == appServerRuntimeCodexID ||
			runtimeID == appServerRuntimeClaudeID ||
			runtimeID == appServerRuntimeAgyID || runtimeID == appServerRuntimePiID)
	if requiresGatewayCWD(method) && !allowsControlledGlobalList {
		if !validated.hasCWD {
			return validated, fmt.Errorf("%s.cwd 必须来自 projects allowlist 或 browse_roots", method)
		}
	}
	roots, err := collectWritableRoots(params)
	if err != nil {
		return validated, err
	}
	seenRoots := map[string]struct{}{}
	for _, root := range roots {
		if root == validated.cwd && validated.cwdScopeOK {
			continue
		}
		if _, seen := seenRoots[root]; seen {
			continue
		}
		seenRoots[root] = struct{}{}
		// writableRoots 不随 browse_roots 放宽：browse workspace 的可写范围只有 cwd 本身
		//（上面 root == cwd 已放行），其余仍要求命中项目 allowlist。
		if _, ok := r.projectForGatewayPath(root); !ok {
			return validated, fmt.Errorf("sandboxPolicy.writableRoots 必须来自 projects allowlist")
		}
	}
	collectedInputPaths, err := collectGatewayInputPaths(method, params)
	if err != nil {
		return validated, err
	}
	for _, path := range collectedInputPaths.localImages {
		// localImage 无论是否位于项目内，都必须在 canonical target 上确认
		// 当前 agentd 用户能够读取真实图片，不能让项目 allowlist 绕过文件校验。
		realPath, err := validateGatewayLocalImagePath(path.path)
		if err != nil {
			return validated, fmt.Errorf("%s.input.localImage.path %w", method, err)
		}
		// 后续 upstream 会重新打开 localImage.path。转发 canonical path，避免
		// 客户端提交的符号链接在校验后被替换成另一个未验证目标。
		path.input["path"] = realPath
		validated.rewroteLocalImagePath = true
	}
	if method != "turn/steer" && method != "thread/queue/add" {
		for _, path := range collectedInputPaths.mentions {
			if _, ok := r.projectForGatewayPath(path); ok {
				continue
			}
			// browse/worktree workspace 的结构化文件输入（图片/mention）允许引用绑定目录内的文件，
			// 但不允许引用允许根下的 sibling 目录，保持和 cwd 一样的精确边界。
			if validated.cwdScopeOK && (validated.cwdScope.browse || validated.cwdScope.managed) && gatewayScopeContainsPath(validated.cwdScope, path) {
				continue
			}
			return validated, fmt.Errorf("%s.input path 必须来自 projects allowlist", method)
		}
	}
	committedPendingUse = true
	return validated, nil
}

// slashCommand/list 只读命令目录：sandboxPolicy 只用来选出该执行边界下 Claude Code 认识的命令
// （受限档位不加载本机设置），不授予任何执行权限，因此只校验形状，转发时也只保留 type。
func validateGatewaySlashCommandListParams(params map[string]any) error {
	if value, exists := params["sandboxPolicy"]; exists && value != nil {
		if _, ok := gatewaySlashCommandSandboxType(value); !ok {
			return fmt.Errorf("slashCommand/list.sandboxPolicy.type 必须是 readOnly、workspaceWrite 或 dangerFullAccess")
		}
	}
	if _, exists := params["forceReload"]; exists {
		if _, ok := gatewayBoolParam(params, "forceReload"); !ok {
			return fmt.Errorf("slashCommand/list.forceReload 必须是布尔值")
		}
	}
	return nil
}

func gatewaySlashCommandSandboxType(value any) (string, bool) {
	policy, ok := value.(map[string]any)
	if !ok {
		return "", false
	}
	sandboxType, ok := gatewayStringParam(policy, "type")
	if !ok {
		return "", false
	}
	switch normalizePolicyValue(sandboxType) {
	case "readonly":
		return "readOnly", true
	case "workspacewrite":
		return "workspaceWrite", true
	case "dangerfullaccess":
		return "dangerFullAccess", true
	default:
		return "", false
	}
}

func gatewaySingleListCWD(params map[string]any, method string) (string, error) {
	raw, ok := params["cwds"]
	if !ok {
		return "", fmt.Errorf("%s.cwds 必须包含一个授权工作区", method)
	}
	values, ok := raw.([]any)
	if !ok || len(values) != 1 {
		return "", fmt.Errorf("%s.cwds 只能包含一个授权工作区", method)
	}
	cwd, ok := values[0].(string)
	cwd = strings.TrimSpace(cwd)
	if !ok || cwd == "" {
		return "", fmt.Errorf("%s.cwds 必须包含一个授权工作区", method)
	}
	return cwd, nil
}

func gatewayMethodNeedsManagedPendingUse(method string) bool {
	switch strings.TrimSpace(method) {
	case "thread/start", "thread/resume", "thread/fork", "thread/takeover":
		return true
	default:
		return false
	}
}

func requiresGatewayCWD(method string) bool {
	switch method {
	case "thread/list", "thread/start", "thread/resume", "thread/fork", "thread/takeover", "turn/start", "permissionProfile/list", "slashCommand/list":
		return true
	default:
		return false
	}
}

func gatewayPermissionProfileID(value any) (string, bool) {
	profileID, ok := value.(string)
	profileID = strings.TrimSpace(profileID)
	if !ok || profileID == "" || len(profileID) > 256 || strings.ContainsAny(profileID, "\x00\r\n") {
		return "", false
	}
	return profileID, true
}

func gatewayStringParam(params map[string]any, key string) (string, bool) {
	value, ok := params[key]
	if !ok {
		return "", false
	}
	text, ok := value.(string)
	return strings.TrimSpace(text), ok && strings.TrimSpace(text) != ""
}

func gatewayBoolParam(params map[string]any, key string) (bool, bool) {
	value, ok := params[key]
	if !ok {
		return false, false
	}
	typed, ok := value.(bool)
	return typed, ok
}

type gatewayInputPaths struct {
	localImages []gatewayLocalImageInput
	mentions    []string
}

type gatewayLocalImageInput struct {
	path  string
	input map[string]any
}

// collectGatewayInputPaths 解析结构化输入，并把 localImage 与 mention 分开。
// localImage 在项目外有独立的只读文件验证；mention 仍由调用方按原有 allowlist 校验。
func collectGatewayInputPaths(method string, params map[string]any) (gatewayInputPaths, error) {
	paths := gatewayInputPaths{}
	raw, ok := params["input"]
	if !ok {
		return paths, nil
	}
	items, ok := raw.([]any)
	if !ok {
		return paths, fmt.Errorf("%s.input 必须是数组", method)
	}
	for _, item := range items {
		obj, ok := item.(map[string]any)
		if !ok {
			return paths, fmt.Errorf("%s.input item 必须是 object", method)
		}
		inputType, _ := gatewayStringParam(obj, "type")
		switch inputType {
		case "localImage":
			path, ok := gatewayStringParam(obj, "path")
			if !ok {
				return paths, fmt.Errorf("%s.input.%s.path 不能为空", method, inputType)
			}
			paths.localImages = append(paths.localImages, gatewayLocalImageInput{path: path, input: obj})
		case "mention":
			path, ok := gatewayStringParam(obj, "path")
			if !ok {
				return paths, fmt.Errorf("%s.input.%s.path 不能为空", method, inputType)
			}
			paths.mentions = append(paths.mentions, path)
		case "skill":
			// Skill 可能来自用户级 / 管理员级 skill root 或插件缓存，不属于当前项目工作区；
			// gateway 只校验字段完整性，不把 skill.path 当作文件输入路径做 allowlist 限制。
			if _, ok := gatewayStringParam(obj, "path"); !ok {
				return paths, fmt.Errorf("%s.input.skill.path 不能为空", method)
			}
		case "image":
			// fileId 属于上游附件仓库，当前网关无法按项目路径确认其归属。
			// 即使同时带 url，也不能把未授权的附件引用静默透传给新版服务端。
			if fileID, exists := obj["fileId"]; exists && fileID != nil {
				return paths, fmt.Errorf("%s.input.image.fileId 尚未开放，请使用 image.url 或 localImage.path", method)
			}
			url, ok := gatewayStringParam(obj, "url")
			if !ok {
				return paths, fmt.Errorf("%s.input.image.url 不能为空", method)
			}
			if strings.HasPrefix(strings.ToLower(url), "file:") {
				return paths, fmt.Errorf("%s.input.image.url 不允许 file URL，请使用 localImage.path", method)
			}
		case "text":
		default:
			return paths, fmt.Errorf("%s.input 类型不支持：%s", method, inputType)
		}
	}
	return paths, nil
}

// collectUserInputPaths 保留原有调用方接口，但只返回 mention 路径。
// 项目外 localImage 不应进入 mention 的 allowlist 校验，而是由 gateway policy
// 在转发前单独执行只读图片验证。
func collectUserInputPaths(method string, params map[string]any) ([]string, error) {
	paths, err := collectGatewayInputPaths(method, params)
	if err != nil {
		return nil, err
	}
	return paths.mentions, nil
}

func validateGatewayLocalImagePath(raw string) (string, error) {
	path := strings.TrimSpace(raw)
	if path == "" {
		return "", fmt.Errorf("路径不能为空")
	}
	absolutePath, err := filepath.Abs(path)
	if err != nil {
		return "", fmt.Errorf("路径不可解析")
	}
	realPath, err := filepath.EvalSymlinks(absolutePath)
	if err != nil {
		return "", gatewayLocalImagePathError(err)
	}
	// 先拒绝稳定存在的目录、FIFO 和设备文件，再调用可能阻塞的 open。
	// open 后还会从同一个文件描述符复核一次，缩小路径替换窗口。
	pathStat, err := os.Stat(realPath)
	if err != nil {
		return "", gatewayLocalImagePathError(err)
	}
	if !pathStat.Mode().IsRegular() {
		return "", fmt.Errorf("必须指向普通文件")
	}

	file, err := os.Open(realPath)
	if err != nil {
		return "", gatewayLocalImagePathError(err)
	}
	defer file.Close()

	stat, err := file.Stat()
	if err != nil {
		return "", gatewayLocalImagePathError(err)
	}
	if !stat.Mode().IsRegular() {
		return "", fmt.Errorf("必须指向普通文件")
	}
	if stat.Size() > gatewayLocalImageMaxBytes {
		return "", fmt.Errorf("文件不能超过 %d MB", gatewayLocalImageMaxBytes>>20)
	}

	config, format, err := image.DecodeConfig(file)
	if err != nil || !gatewaySupportedLocalImageFormat(format) {
		return "", fmt.Errorf("内容不是受支持的 PNG、JPEG、GIF 或 WebP 图片")
	}
	if config.Width <= 0 || config.Height <= 0 ||
		int64(config.Width) > gatewayLocalImageMaxPixels/int64(config.Height) {
		return "", fmt.Errorf("图片像素不能超过 %d", gatewayLocalImageMaxPixels)
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", gatewayLocalImagePathError(err)
	}
	// DecodeConfig 只能证明文件头成立。完整解码同一个已打开的文件描述符，避免
	// 把截断文件或只伪造 magic bytes 的普通文件转交给长期运行的 app-server。
	if _, decodedFormat, err := image.Decode(file); err != nil || decodedFormat != format {
		return "", fmt.Errorf("图片内容损坏或不完整")
	}
	return realPath, nil
}

func gatewayLocalImagePathError(err error) error {
	if message, ok := pathAccessDeniedMessage(err); ok {
		return errors.New(message)
	}
	return fmt.Errorf("不存在或不可访问")
}

func gatewaySupportedLocalImageFormat(format string) bool {
	switch format {
	case "png", "jpeg", "gif", "webp":
		return true
	}
	return false
}

func validateGatewayCollaborationMode(value any) error {
	mode, ok := value.(map[string]any)
	if !ok {
		return fmt.Errorf("collaborationMode 必须是 object")
	}
	if hasDangerousConfigSandbox(mode) {
		return fmt.Errorf("collaborationMode 不允许 dangerFullAccess")
	}
	modeValue, ok := gatewayStringParam(mode, "mode")
	if !ok {
		return fmt.Errorf("collaborationMode.mode 必须是 plan/default")
	}
	switch modeValue {
	case "plan", "default":
	default:
		return fmt.Errorf("collaborationMode.mode 不支持：%s", modeValue)
	}
	settings, ok := mode["settings"].(map[string]any)
	if !ok {
		return fmt.Errorf("collaborationMode.settings 必须是 object")
	}
	if model, ok := settings["model"]; ok && model != nil {
		if text, ok := model.(string); !ok || strings.TrimSpace(text) == "" {
			return fmt.Errorf("collaborationMode.settings.model 必须是非空字符串")
		}
	}
	if developerInstructions, ok := settings["developer_instructions"]; ok && developerInstructions != nil {
		return fmt.Errorf("collaborationMode.settings.developer_instructions 只能是 null")
	}
	if developerInstructions, ok := settings["developerInstructions"]; ok && developerInstructions != nil {
		return fmt.Errorf("collaborationMode.settings.developerInstructions 只能是 null")
	}
	if effort, ok := settings["reasoning_effort"]; ok && effort != nil {
		text, ok := effort.(string)
		if !ok {
			return fmt.Errorf("collaborationMode.settings.reasoning_effort 必须是字符串或 null")
		}
		switch text {
		// 网关只校验 app-server 已知枚举；具体模型和账号是否支持 Max/Ultra，
		// 继续交给 runtime 的 model/list 能力与上游校验决定。
		case "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra":
		default:
			return fmt.Errorf("collaborationMode.settings.reasoning_effort 不支持：%s", text)
		}
	}
	return nil
}

func (r *Router) projectForGatewayPath(raw string) (projects.Project, bool) {
	project, _, ok := r.projectForGatewayPathWithRealPath(raw)
	return project, ok
}

func (r *Router) projectForGatewayPathWithRealPath(raw string) (projects.Project, string, bool) {
	path := strings.TrimSpace(raw)
	if path == "" {
		return projects.Project{}, "", false
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return projects.Project{}, "", false
	}
	realPath, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return projects.Project{}, "", false
	}
	project, ok := r.projects.FindByPathVerifyingMatch(realPath)
	return project, realPath, ok
}

// gatewayScopeForPath 把路径解析成授权作用域：优先命中 projects allowlist（项目作用域），
// 否则若在 browse_roots 内则得到精确目录作用域；两者都不命中即未授权。
func (r *Router) gatewayScopeForPath(raw string) (gatewayScope, bool) {
	scope, _, ok := r.gatewayScopeForPathWithPendingUse(raw, false)
	return scope, ok
}

func (r *Router) gatewayScopeForPathWithPendingUse(raw string, acquirePendingUse bool) (gatewayScope, string, bool) {
	return r.gatewayScopeForExactPathWithPendingUse(strings.TrimSpace(raw), acquirePendingUse)
}

// 文件系统返回的名字可能以空白结尾。只分离输入清理，所有入口仍共用同一套路径解析和授权。
func (r *Router) gatewayScopeForExactPathWithPendingUse(path string, acquirePendingUse bool) (gatewayScope, string, bool) {
	if path == "" {
		return gatewayScope{}, "", false
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return gatewayScope{}, "", false
	}
	realPath, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return gatewayScope{}, "", false
	}
	if project, ok := r.projects.FindByPathVerifyingMatch(realPath); ok {
		return gatewayScope{id: project.ID, realPath: realPath, project: project}, "", true
	}

	// managed checkout 的路径授权、LastUsedAt 推进和 pending-use 计数
	// 必须在同一 cleanup 临界区完成；否则普通 delete 可在“授权已通过、
	// pending thread 尚未登记”的窗口删掉 cwd。
	r.managedWorktreeCleanupMu.Lock()
	if worktree, ok := r.managedWorktreeForPathLocked(realPath); ok {
		pendingPath := ""
		if acquirePendingUse {
			pendingPath = worktree.Path
			r.acquireManagedWorktreePendingUseLocked(pendingPath)
		}
		r.managedWorktreeCleanupMu.Unlock()
		return gatewayScope{
			id:       workspaceIDForRealPath(worktree.Path),
			realPath: realPath,
			project:  worktree.RootProject,
			managed:  true,
		}, pendingPath, true
	}
	r.managedWorktreeCleanupMu.Unlock()
	if r.realPathInBrowseRoots(realPath) {
		return gatewayScope{id: workspaceIDForRealPath(realPath), realPath: realPath, browse: true}, "", true
	}
	return gatewayScope{}, "", false
}

// canonicalMissingPath 解析已移动或删除目录的规范路径（C14/C15）：
// 仅当目标路径本身在磁盘上真实缺失（os.Lstat 返回 os.ErrNotExist）时才进入兜底；
// 若目标实际存在（含指向授权范围外的末端符号链接、悬空链接）或遇到权限/循环错误，直接拒绝。
// 向上回溯时同样逐段检查 os.Lstat，对最近存在的祖先执行 EvalSymlinks 并确认其为目录后再拼回缺失尾段。
func canonicalMissingPath(abs string) (string, bool) {
	cleaned := filepath.Clean(abs)
	if !filepath.IsAbs(cleaned) {
		return "", false
	}
	if _, err := os.Lstat(cleaned); err == nil || !errors.Is(err, os.ErrNotExist) {
		return "", false
	}
	var tail []string
	cur := cleaned
	for {
		_, err := os.Lstat(cur)
		if err == nil {
			realAncestor, evalErr := filepath.EvalSymlinks(cur)
			if evalErr != nil {
				return "", false
			}
			info, statErr := os.Stat(realAncestor)
			if statErr != nil || !info.IsDir() {
				return "", false
			}
			parts := append([]string{realAncestor}, tail...)
			return filepath.Join(parts...), true
		}
		if !errors.Is(err, os.ErrNotExist) {
			return "", false
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return "", false
		}
		base := filepath.Base(cur)
		if base == "" || base == "." || base == ".." {
			return "", false
		}
		tail = append([]string{base}, tail...)
		cur = parent
	}
}

// gatewayReadOnlyScopeForHistoryPath 仅用于只读历史发现与读取（thread/list / thread/read）。
// 当会话原工作目录被移动或删除时，若其规范路径仍落在已登记项目或 browse_roots 范围内，
// 返回 missing=true 的只读作用域，让历史仍可找回并提示路径缺失，写操作路径不受影响（C14/C15）。
func (r *Router) gatewayReadOnlyScopeForHistoryPath(raw string) (gatewayScope, bool) {
	if scope, ok := r.gatewayScopeForPath(raw); ok {
		return scope, true
	}
	path := strings.TrimSpace(raw)
	if path == "" {
		return gatewayScope{}, false
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return gatewayScope{}, false
	}
	canonicalMissing, ok := canonicalMissingPath(abs)
	if !ok {
		return gatewayScope{}, false
	}
	if project, found := r.projects.FindByPath(canonicalMissing); found {
		return gatewayScope{
			id:       project.ID,
			realPath: canonicalMissing,
			project:  project,
			missing:  true,
		}, true
	}
	if r.realPathInBrowseRoots(canonicalMissing) {
		return gatewayScope{
			id:       workspaceIDForRealPath(canonicalMissing),
			realPath: canonicalMissing,
			browse:   true,
			missing:  true,
		}, true
	}
	return gatewayScope{}, false
}

// realPathInBrowseRoots 期望传入已 EvalSymlinks 的路径；browse root 自身每次惰性
// canonical 化，配置后新建的目录也能即时生效。
func (r *Router) realPathInBrowseRoots(realPath string) bool {
	for _, root := range r.cfg.BrowseRoots {
		value := strings.TrimSpace(root)
		if value == "" {
			continue
		}
		abs, err := filepath.Abs(value)
		if err != nil {
			continue
		}
		realRoot, err := filepath.EvalSymlinks(abs)
		if err != nil {
			continue
		}
		if realPathWithin(realRoot, realPath) {
			return true
		}
	}
	return false
}

func gatewayScopeContainsPath(scope gatewayScope, raw string) bool {
	path := strings.TrimSpace(raw)
	if path == "" {
		return false
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return false
	}
	realPath, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return false
	}
	return realPathWithin(scope.realPath, realPath)
}

func realPathWithin(root, path string) bool {
	rel, err := filepath.Rel(root, path)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator)))
}

func collectWritableRoots(value any) ([]string, error) {
	var roots []string
	if err := collectWritableRootsInto(value, &roots); err != nil {
		return nil, err
	}
	return roots, nil
}

func collectWritableRootsInto(value any, roots *[]string) error {
	switch typed := value.(type) {
	case map[string]any:
		for key, child := range typed {
			if strings.EqualFold(key, "writableRoots") {
				items, ok := child.([]any)
				if !ok {
					return fmt.Errorf("sandboxPolicy.writableRoots 必须是字符串数组")
				}
				for _, item := range items {
					root, ok := item.(string)
					if !ok || strings.TrimSpace(root) == "" {
						return fmt.Errorf("sandboxPolicy.writableRoots 必须是字符串数组")
					}
					*roots = append(*roots, strings.TrimSpace(root))
				}
				continue
			}
			if err := collectWritableRootsInto(child, roots); err != nil {
				return err
			}
		}
	case []any:
		for _, child := range typed {
			if err := collectWritableRootsInto(child, roots); err != nil {
				return err
			}
		}
	}
	return nil
}

func hasApprovalPolicyNever(value any) bool {
	switch typed := value.(type) {
	case map[string]any:
		for key, child := range typed {
			if normalizePolicyValue(key) == "approvalpolicy" {
				if text, ok := child.(string); ok && strings.EqualFold(strings.TrimSpace(text), "never") {
					return true
				}
			}
			if hasApprovalPolicyNever(child) {
				return true
			}
		}
	case []any:
		for _, child := range typed {
			if hasApprovalPolicyNever(child) {
				return true
			}
		}
	}
	return false
}

func gatewayAllowsNoApproval(runtimeID string, method string, params map[string]any) bool {
	runtimeID = normalizeAppServerRuntimeID(runtimeID)
	// 只有显式完全访问才携带 approvalPolicy=never。
	if runtimeID != appServerRuntimeCodexID && runtimeID != appServerRuntimeClaudeID && runtimeID != appServerRuntimeAgyID && runtimeID != appServerRuntimePiID {
		return false
	}
	if profileID, ok := gatewayPermissionProfileID(params["permissions"]); ok && runtimeID == "codex" {
		return strings.EqualFold(strings.TrimSpace(profileID), ":danger-full-access")
	}
	switch method {
	case "thread/start", "thread/resume", "thread/fork":
		sandbox, ok := gatewayStringParam(params, "sandbox")
		return ok && normalizePolicyValue(sandbox) == "dangerfullaccess"
	case "turn/steer":
		if runtimeID != appServerRuntimePiID {
			return false
		}
		fallthrough
	case "turn/start", "thread/settings/update":
		sandbox, _ := params["sandboxPolicy"].(map[string]any)
		sandboxType, ok := gatewayStringParam(sandbox, "type")
		return ok && normalizePolicyValue(sandboxType) == "dangerfullaccess"
	default:
		return false
	}
}

func hasNetworkAccessEnabled(value any) bool {
	switch typed := value.(type) {
	case map[string]any:
		for key, child := range typed {
			if normalizePolicyValue(key) == "networkaccess" {
				if enabled, ok := child.(bool); ok && enabled {
					return true
				}
				if text, ok := child.(string); ok && strings.EqualFold(strings.TrimSpace(text), "true") {
					return true
				}
			}
			if hasNetworkAccessEnabled(child) {
				return true
			}
		}
	case []any:
		for _, child := range typed {
			if hasNetworkAccessEnabled(child) {
				return true
			}
		}
	}
	return false
}

func hasDangerousConfigSandbox(value any) bool {
	return hasDangerousConfigSandboxValue(value, "")
}

func hasDangerousConfigSandboxValue(value any, parentKey string) bool {
	switch typed := value.(type) {
	case map[string]any:
		for key, child := range typed {
			normalizedKey := normalizePolicyValue(key)
			if normalizedKey == "dangerfullaccess" {
				return true
			}
			if normalizedKey == "sandbox" || normalizedKey == "sandboxmode" || (parentKey == "sandboxpolicy" && normalizedKey == "type") {
				if text, ok := child.(string); ok && normalizePolicyValue(text) == "dangerfullaccess" {
					return true
				}
			}
			if hasDangerousConfigSandboxValue(child, normalizedKey) {
				return true
			}
		}
	case []any:
		for _, child := range typed {
			if hasDangerousConfigSandboxValue(child, parentKey) {
				return true
			}
		}
	}
	return false
}

func normalizePolicyValue(value string) string {
	value = strings.ToLower(strings.TrimSpace(value))
	value = strings.ReplaceAll(value, "-", "")
	value = strings.ReplaceAll(value, "_", "")
	return value
}

func writeGatewayPolicyError(conn *websocket.Conn, mu *sync.Mutex, policyErr *appServerGatewayPolicyError) bool {
	payload, err := gatewayPolicyErrorPayload(policyErr)
	return err == nil && writeWebSocketFrame(conn, mu, websocket.TextMessage, payload) == nil
}

func gatewayPolicyErrorPayload(policyErr *appServerGatewayPolicyError) ([]byte, error) {
	id := json.RawMessage("null")
	if policyErr.id != nil && len(*policyErr.id) > 0 {
		id = *policyErr.id
	}
	errorBody := map[string]any{
		"code":    appServerPolicyErrorCode,
		"message": policyErr.message,
	}
	if len(policyErr.data) > 0 {
		errorBody["data"] = policyErr.data
	}
	return json.Marshal(map[string]any{
		"id":    id,
		"error": errorBody,
	})
}

func sanitizeGatewayURL(raw string) string {
	parsed, err := url.Parse(raw)
	if err != nil {
		return "[invalid-url]"
	}
	parsed.User = nil
	parsed.RawQuery = ""
	return parsed.String()
}
