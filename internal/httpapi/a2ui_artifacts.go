package httpapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
)

const (
	a2uiArtifactCapability     = "a2ui_artifact_v1"
	artifactCapabilitiesHeader = "X-Mimi-Artifact-Capabilities"
	artifactErrorHeader        = "X-Mimi-Artifact-Error"
	artifactErrorFileNotFound  = "file_not_found"

	htmlArtifactKind = "html"
	a2uiArtifactKind = "a2ui"

	a2uiMaxSize            = 128 << 10
	maxTrackedTurnOutcomes = 512
)

// a2uiRuntimeLocal 判断指定 runtime 是否在本机直接访问本地工作区。
// Windows 缺少逐级 O_NOFOLLOW 与单链属主验证，SSH Codex 运行在远端主机，均不开放本机读取授权。
func a2uiRuntimeLocal(cfg config.Config, runtimeID string) bool {
	if runtime.GOOS == "windows" {
		return false
	}
	switch normalizeAppServerRuntimeID(runtimeID) {
	case appServerRuntimeCodexID:
		return cfg.Codex.IsEnabled() && strings.EqualFold(strings.TrimSpace(cfg.AppServer.Transport), "local")
	case appServerRuntimeClaudeID:
		return cfg.Claude.Enabled
	case appServerRuntimeAgyID:
		return cfg.Agy.Enabled
	default:
		return false
	}
}

func a2uiArtifactAvailable(cfg config.Config) bool {
	return a2uiRuntimeLocal(cfg, appServerRuntimeCodexID) ||
		a2uiRuntimeLocal(cfg, appServerRuntimeClaudeID) ||
		a2uiRuntimeLocal(cfg, appServerRuntimeAgyID)
}

// artifactClientCapabilities 解析客户端在 WebSocket 握手时声明的 artifact 能力。
// 省略该 header 时保持对已发布 iOS 客户端的向后兼容：仅启用 interactive_artifact_v1，不开启 a2ui_artifact_v1。
func artifactClientCapabilities(req *http.Request) (wantsHTML, wantsA2UI, ok bool) {
	values := req.Header.Values(artifactCapabilitiesHeader)
	if len(values) == 0 {
		return true, false, true
	}
	if len(values) != 1 {
		return false, false, false
	}
	raw := values[0]
	if len(raw) == 0 || len(raw) > 512 || strings.ContainsAny(raw, "\r\n\x00") {
		return false, false, false
	}
	for _, part := range strings.Split(raw, ",") {
		switch strings.TrimSpace(part) {
		case htmlArtifactCapability:
			wantsHTML = true
		case a2uiArtifactCapability:
			wantsA2UI = true
		}
	}
	return wantsHTML, wantsA2UI, wantsHTML || wantsA2UI
}

func (r *Router) artifactCapabilityEnabledForKind(kind string) bool {
	switch kind {
	case htmlArtifactKind:
		return r.capabilities.enabled(htmlArtifactCapability)
	case a2uiArtifactKind:
		return r.capabilities.enabled(a2uiArtifactCapability)
	default:
		return false
	}
}

func (r *Router) primaryUnavailableArtifactCapability() string {
	if r.capabilities.status(a2uiArtifactCapability).State == capabilityStateLocallyDisabled &&
		r.capabilities.status(htmlArtifactCapability).State != capabilityStateLocallyDisabled {
		return a2uiArtifactCapability
	}
	return htmlArtifactCapability
}

// configuredWorkspaceAliasForThread 只在 project.Path 与 project.RealPath 存在别名关系
// （如符号链接项目根或 macOS /var -> /private/var）时，返回严格对应 thread.cwd 的别名根。
// 当 thread.cwd 是项目子目录时，绝不返回整个项目根，避免兄弟子目录路径被误锚定到当前工作区。
func (r *Router) configuredWorkspaceAliasForThread(scopeID, workspaceRoot string) string {
	if r == nil || r.projects == nil || scopeID == "" || workspaceRoot == "" {
		return ""
	}
	project, ok := r.projects.GetCached(scopeID)
	if !ok {
		return ""
	}
	cleanPath := filepath.Clean(project.Path)
	cleanReal := filepath.Clean(project.RealPath)
	if project.RealPath == "" {
		cleanReal = cleanPath
	}
	cleanCWD := filepath.Clean(workspaceRoot)
	if !filepath.IsAbs(cleanPath) || !filepath.IsAbs(cleanReal) || !filepath.IsAbs(cleanCWD) || cleanPath == cleanReal {
		return ""
	}
	if cleanCWD == cleanReal {
		return cleanPath
	}
	if relSub, ok := strictRelPathWithin(cleanReal, cleanCWD); ok {
		return filepath.Join(cleanPath, relSub)
	}
	return ""
}

func (s *htmlArtifactRegistry) revokeTurn(policy *appServerGatewayPolicy, threadID, turnID string) {
	if s == nil || policy == nil || threadID == "" || turnID == "" || s.boundCount.Load() == 0 {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, client := range s.clients {
		for id, g := range client.grants {
			if g.policy == policy && g.descriptor.Kind == a2uiArtifactKind &&
				g.owner.id == threadID && g.descriptor.TurnID == turnID {
				delete(client.grants, id)
			}
		}
	}
}

func turnOutcomeKey(threadID, turnID string) string {
	return threadID + "\x00" + turnID
}

func (p *appServerGatewayPolicy) recordTurnOutcome(threadID, turnID, status string) {
	if p == nil || threadID == "" || turnID == "" || status == "" {
		return
	}
	key := turnOutcomeKey(threadID, turnID)
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.turnOutcomes == nil {
		p.turnOutcomes = make(map[string]string)
	}
	if _, exists := p.turnOutcomes[key]; !exists {
		if len(p.turnOutcomeOrder) >= maxTrackedTurnOutcomes {
			oldest := p.turnOutcomeOrder[0]
			copy(p.turnOutcomeOrder, p.turnOutcomeOrder[1:])
			p.turnOutcomeOrder = p.turnOutcomeOrder[:len(p.turnOutcomeOrder)-1]
			delete(p.turnOutcomes, oldest)
		}
		p.turnOutcomeOrder = append(p.turnOutcomeOrder, key)
	}
	p.turnOutcomes[key] = status
}

// isHistoryTurnCompletedForA2UI 要求该轮次已经在本连接上被明确观测为 completed
// （来自 turn/completed、thread/turns/list、thread/read 或 thread/resume），
// 对未知或已淘汰的轮次 fail-closed，避免 thread/items/list 绕过失败/中断/进行中状态检查。
func (p *appServerGatewayPolicy) isHistoryTurnCompletedForA2UI(threadID, turnID string) bool {
	if p == nil || threadID == "" || turnID == "" {
		return false
	}
	p.mu.Lock()
	status, ok := p.turnOutcomes[turnOutcomeKey(threadID, turnID)]
	p.mu.Unlock()
	return ok && status == "completed"
}

// isTerminalFailureTurnForA2UI 判断该轮次是否已进入失败或中断等非成功终态。
// 实时 item/completed 在三种 runtime 上均先于 turn/completed 到达，因此进行中的 turn 需放行；
// 一旦后续收到 failed/interrupted 或非重试 error，会立即吊销对应 A2UI 授权并拒绝读取。
func (p *appServerGatewayPolicy) isTerminalFailureTurnForA2UI(threadID, turnID string) bool {
	if p == nil || threadID == "" || turnID == "" {
		return true
	}
	p.mu.Lock()
	status, ok := p.turnOutcomes[turnOutcomeKey(threadID, turnID)]
	p.mu.Unlock()
	return ok && status != "completed" && status != "inProgress"
}

func (p *appServerGatewayPolicy) observeTurnOutcomeNotification(frame *appServerGatewayFrame) {
	if p == nil || frame == nil || gatewayErrorWillRetry(frame) {
		return
	}
	method := strings.TrimSpace(frame.Method)
	if method != "turn/started" && method != "turn/completed" && method != "error" {
		return
	}
	threadID, turnID, _ := appServerGatewayServerRequestScope(frame.Params)
	if threadID == "" || turnID == "" {
		return
	}
	switch method {
	case "turn/started":
		p.recordTurnOutcome(threadID, turnID, "inProgress")
	case "error":
		p.recordTurnOutcome(threadID, turnID, "failed")
		if p.router != nil {
			p.router.artifacts.revokeTurn(p, threadID, turnID)
		}
	case "turn/completed":
		status := turnStatusFromParams(frame.Params)
		if status == "" {
			return
		}
		p.recordTurnOutcome(threadID, turnID, status)
		if status != "completed" && p.router != nil {
			p.router.artifacts.revokeTurn(p, threadID, turnID)
		}
	}
}

func turnStatusFromParams(rawParams json.RawMessage) string {
	params, err := decodeGatewayParams(rawParams)
	if err != nil {
		return ""
	}
	if turn, ok := params["turn"].(map[string]any); ok {
		if status, ok := turn["status"].(string); ok {
			return strings.TrimSpace(status)
		}
	}
	if status, ok := params["status"].(string); ok {
		return strings.TrimSpace(status)
	}
	return ""
}

// recordHistoryTurnOutcomes 从已获准转发的 turns 历史页登记每个 turn 的状态，
// 供随后的 thread/items/list 复用，防止失败/中断/进行中轮次通过 items 分页拿到 A2UI 授权。
func (p *appServerGatewayPolicy) recordHistoryTurnOutcomes(payload []byte, history appServerGatewayPendingHistoryRequest) {
	if p == nil || history.threadID == "" || len(payload) == 0 {
		return
	}
	switch history.method {
	case "thread/turns/list", "thread/read", "thread/resume":
	default:
		return
	}
	if !bytes.Contains(payload, []byte(`"status"`)) {
		return
	}
	var frame struct {
		Result struct {
			Data []struct {
				ID     string `json:"id"`
				Status string `json:"status"`
			} `json:"data"`
			Thread struct {
				ID    string `json:"id"`
				Turns []struct {
					ID     string `json:"id"`
					Status string `json:"status"`
				} `json:"turns"`
			} `json:"thread"`
		} `json:"result"`
	}
	if json.Unmarshal(payload, &frame) != nil {
		return
	}
	record := func(turnID, status string) {
		turnID = strings.TrimSpace(turnID)
		status = strings.TrimSpace(status)
		if turnID == "" || status == "" {
			return
		}
		p.recordTurnOutcome(history.threadID, turnID, status)
		if status != "completed" && p.router != nil {
			p.router.artifacts.revokeTurn(p, history.threadID, turnID)
		}
	}
	if history.method == "thread/turns/list" {
		for _, turn := range frame.Result.Data {
			record(turn.ID, turn.Status)
		}
		return
	}
	if frame.Result.Thread.ID != "" && frame.Result.Thread.ID != history.threadID {
		return
	}
	for _, turn := range frame.Result.Thread.Turns {
		record(turn.ID, turn.Status)
	}
}

// a2uiAssistantPhaseAllowed 允许 Codex 的 final_answer 以及 Claude/Antigravity 的空 phase，
// 明确排除 commentary 及其他非最终答复阶段。
func a2uiAssistantPhaseAllowed(item map[string]any) bool {
	raw, exists := item["phase"]
	if !exists || raw == nil {
		return true
	}
	phase, ok := raw.(string)
	if !ok {
		return false
	}
	phase = strings.TrimSpace(phase)
	return phase == "" || phase == "final_answer"
}

func a2uiItemStatusAllowed(item map[string]any) bool {
	raw, exists := item["status"]
	if !exists || raw == nil {
		return true
	}
	status, ok := raw.(string)
	if !ok {
		return false
	}
	status = strings.TrimSpace(status)
	return status == "" || status == "completed"
}

func (p *appServerGatewayPolicy) appendA2UIGrants(
	grants []*htmlGrant,
	gen uint64,
	thread appServerGatewayAllowedThread,
	configuredRoot string,
	turnID, itemID, content string,
) []*htmlGrant {
	refs := extractA2UIArtifactReferences(content, thread.cwd, configuredRoot)
	for ordinal, ref := range refs {
		if len(grants) >= 32 || ordinal >= a2uiMaxPerItem {
			break
		}
		anchor, _ := json.Marshal([]any{p.runtimeID, thread.id, turnID, itemID, ordinal, a2uiArtifactKind, ref.relPath})
		digest := sha256.Sum256(anchor)
		var opaque [16]byte
		if _, err := rand.Read(opaque[:]); err != nil {
			continue
		}
		descriptor := htmlBlock{
			BlockID:      hex.EncodeToString(digest[:16]),
			ArtifactID:   hex.EncodeToString(opaque[:]),
			ThreadID:     thread.id,
			TurnID:       turnID,
			ItemID:       itemID,
			Anchor:       ordinal,
			Kind:         a2uiArtifactKind,
			RelativePath: ref.relPath,
		}
		grants = append(grants, &htmlGrant{
			policy:     p,
			sinkGen:    gen,
			owner:      thread,
			path:       ref.absPath,
			relPath:    ref.relPath,
			descriptor: descriptor,
			delivered:  make(chan struct{}),
			expires:    time.Now().Add(htmlGrantTTL),
		})
	}
	return grants
}

func (r *Router) readA2UIArtifactFile(ctx context.Context, g *htmlGrant) ([]byte, error) {
	if g == nil || g.descriptor.Kind != a2uiArtifactKind || !a2uiRuntimeLocal(r.cfg, g.owner.runtimeID) {
		return nil, errFilePathOutsideScope
	}
	scope, ok := r.gatewayScopeForPath(g.owner.cwd)
	if !ok || scope.id != g.owner.scopeID || scope.realPath != g.owner.cwd {
		return nil, errFilePathOutsideScope
	}
	if g.relPath == "" || strings.HasPrefix(g.relPath, "/") || strings.ContainsAny(g.relPath, "\x00\r\n\\") {
		return nil, errFilePathOutsideScope
	}
	for _, part := range strings.Split(g.relPath, "/") {
		if part == "" || part == "." || part == ".." {
			return nil, errFilePathOutsideScope
		}
	}
	targetPath := filepath.Join(scope.realPath, filepath.FromSlash(g.relPath))
	if targetPath != g.path {
		return nil, errFilePathOutsideScope
	}
	if _, ok := strictRelPathWithin(scope.realPath, targetPath); !ok {
		return nil, errFilePathOutsideScope
	}
	base := filepath.Base(targetPath)
	if len(base) <= len(a2uiArtifactExtension) ||
		!strings.EqualFold(base[len(base)-len(a2uiArtifactExtension):], a2uiArtifactExtension) {
		return nil, errFilePathOutsideScope
	}
	return readVerifiedArtifactFile(ctx, scope.realPath, targetPath, a2uiMaxSize)
}
