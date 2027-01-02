package httpapi

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

// appServerGatewayGlobalListGitWait 是全局发现响应等待 Git 归属判定的上限（#789）。
// 响应策略在每条连接唯一的读循环里同步执行，等待越久，同连接后面的作用域列表、
// 历史读取就排得越久。缓存命中时不需要等待；冷缓存或 Git 变慢时最多等这么久，
// 还没结论时返回重取游标，判定在后台继续并写入缓存。
var appServerGatewayGlobalListGitWait = 300 * time.Millisecond

const gatewayGlobalListTokenPrefix = "mimi_"

type gatewayGlobalListCursor struct {
	upstream      string
	query         string
	samePageRetry bool
}

type agyGlobalListSearch struct {
	term          string
	query         string
	dirs          []string
	params        map[string]any
	matches       []agyGlobalListSearchMatch
	startCursor   string
	samePageRetry bool
	degradedMeta  map[string]any
	worktreeEpoch uint64
}

type agyGlobalListSearchMatch struct {
	raw          json.RawMessage
	claimVersion uint64
}

func (search *agyGlobalListSearch) claimVersionAt(index int, current uint64) uint64 {
	if index < len(search.matches) {
		return search.matches[index].claimVersion
	}
	return current
}

func (p *appServerGatewayPolicy) resolveGlobalListCursor(params map[string]any) error {
	return p.resolveGlobalListCursorForSearch(params, nil)
}

func (p *appServerGatewayPolicy) resolveGlobalListCursorForSearch(params map[string]any, search *agyGlobalListSearch) error {
	raw, exists := params["cursor"]
	if !exists || raw == nil {
		return nil
	}
	token, ok := raw.(string)
	token = strings.TrimSpace(token)
	if !ok || token == "" {
		return fmt.Errorf("thread/list.cursor 必须是非空字符串")
	}
	p.mu.Lock()
	cursor, found := p.globalListCursors[token]
	p.mu.Unlock()
	var query string
	if search != nil {
		query = search.query
	}
	if !found || cursor.query != query {
		return fmt.Errorf("thread/list.cursor 已失效或不属于当前授权连接或查询")
	}
	if search != nil {
		search.samePageRetry = cursor.samePageRetry
	}
	if strings.TrimSpace(cursor.upstream) == "" {
		// 重试首页的 cursor（见 storeGlobalListRetryCursor）：上游首页本来就不带 cursor。
		delete(params, "cursor")
		return nil
	}
	params["cursor"] = cursor.upstream
	return nil
}

func (p *appServerGatewayPolicy) storeGlobalListCursor(upstream string) (string, error) {
	upstream = strings.TrimSpace(upstream)
	if upstream == "" {
		return "", nil
	}
	return p.storeGlobalListCursorToken(upstream)
}

// storeGlobalListRetryCursor 返回一个重新请求同一页的 cursor；upstream 为空表示首页。
// 授权过滤没能判定完本页时用它代替上游的 nextCursor：客户端不会因此认为遍历已经
// 走完，也不会跳过本页未判定的条目（#789）。
func (p *appServerGatewayPolicy) storeGlobalListRetryCursor(upstream string) (string, error) {
	return p.storeGlobalListCursorToken(strings.TrimSpace(upstream))
}

func (p *appServerGatewayPolicy) storeGlobalListCursorToken(upstream string) (string, error) {
	token, err := generateRandomGlobalListToken()
	if err != nil {
		return "", err
	}
	p.mu.Lock()
	p.storeGlobalListCursorsLocked(map[string]gatewayGlobalListCursor{token: {upstream: upstream}})
	p.mu.Unlock()
	return token, nil
}

func (p *appServerGatewayPolicy) storeGlobalListCursorsLocked(cursors map[string]gatewayGlobalListCursor) {
	if p.globalListCursors == nil || len(p.globalListCursors)+len(cursors) > appServerGatewayGlobalCursorMax {
		// 按整页换代，避免后写的反向游标清掉同页的前向游标。
		p.globalListCursors = map[string]gatewayGlobalListCursor{}
	}
	maps.Copy(p.globalListCursors, cursors)
}

func gatewayAgyGlobalListQuery(runtimeID string, params map[string]any, dirs []string) string {
	return gatewayThreadListQueryFingerprint(gatewayThreadListHistoryParams(runtimeID, params, dirs))
}

func (search *agyGlobalListSearch) backwardsQuery() string {
	params := maps.Clone(search.params)
	params["sortDirection"] = "asc"
	if search.params["sortDirection"] == "asc" {
		params["sortDirection"] = "desc"
	}
	return gatewayAgyGlobalListQuery(appServerRuntimeAgyID, params, search.dirs)
}

func (search *agyGlobalListSearch) cursorAt(row threadListStageACandidate, inclusive bool) (string, error) {
	// Agy 的 keyset 游标使用排序时间和 id。按最后返回的命中定位，
	// 避免丢掉同一个上游页内用于确认续页的额外命中。
	field := "updatedAt"
	if key := search.params["sortKey"]; key == nil || key == "created_at" {
		field = "createdAt"
	}
	var timestamp *float64
	if json.Unmarshal(row.itemFields[field], &timestamp) != nil || timestamp == nil {
		return "", fmt.Errorf("Antigravity thread/list 响应缺少有效的排序时间")
	}
	cursor, err := json.Marshal(struct {
		Value     float64 `json:"v"`
		ID        string  `json:"id"`
		Inclusive bool    `json:"incl,omitempty"`
	}{Value: *timestamp, ID: row.threadID, Inclusive: inclusive})
	if err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(cursor), nil
}

func (search *agyGlobalListSearch) matchesThread(fields map[string]json.RawMessage) bool {
	if search.term == "" {
		return true
	}
	var name, preview string
	_ = json.Unmarshal(fields["name"], &name)
	var searchPreview *string
	if raw, ok := fields["searchPreview"]; ok && json.Unmarshal(raw, &searchPreview) == nil && searchPreview != nil {
		preview = *searchPreview
	} else {
		_ = json.Unmarshal(fields["preview"], &preview)
	}
	return strings.Contains(adapterThreadListSearchLower(name+"\n"+preview), search.term)
}

func (p *appServerGatewayPolicy) continueAgyGlobalListSearch(binding threadListRequestBinding, stageA threadListStageACandidates, matches []agyGlobalListSearchMatch) upstreamFrameDecision {
	pending := binding.pendingThread
	search := *pending.agySearch
	search.matches = matches
	if stageA.upstreamListMeta["complete"] == false {
		search.degradedMeta = stageA.upstreamListMeta
	}
	params := maps.Clone(search.params)
	params["cursor"] = stageA.trimmedNextCursor
	request, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": binding.frameID, "method": "thread/list", "params": params,
	})
	if err != nil {
		return p.finalizeThreadListErrorStageB(binding, malformedThreadListPolicyError(binding.frameID, err.Error()))
	}

	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.recheckOrCleanThreadListBindingLocked(binding, p.now(), false) {
		return upstreamFrameDecision{}
	}
	// 同一 RPC 的上游请求串行发送，复用原 id、预算和等待截止时间。
	pending.upstreamCursor = stageA.trimmedNextCursor
	pending.agySearch = &search
	p.pendingThreads[binding.key] = pending
	return upstreamFrameDecision{
		upstreamRequest: request,
		abortUpstreamRequest: func() {
			p.finishAgyGlobalListSearch(binding.key, pending.pendingSeq)
		},
	}
}

func (p *appServerGatewayPolicy) rememberAgySearchClientRequest(id *json.RawMessage) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	key := gatewayRequestIDKey(id)
	if p.closed || p.historyRetired || p.agySearchStopped || p.pendingThreads[key].agySearch == nil {
		return false
	}
	if p.pendingClientRequests == nil {
		p.pendingClientRequests = map[string]appServerGatewayPendingClientRequest{}
	}
	p.pendingClientRequests[key] = appServerGatewayPendingClientRequest{method: "thread/list", createdAt: p.now()}
	return true
}

func (p *appServerGatewayPolicy) canSendAgyGlobalListContinuation() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return !p.closed && !p.historyRetired && !p.agySearchStopped
}

func (p *appServerGatewayPolicy) finishAgyGlobalListSearch(key string, seq uint64) {
	p.mu.Lock()
	history := p.removeAgyGlobalListSearchLocked(key, seq)
	p.mu.Unlock()
	p.releaseHistoryInflight(history)
}

// observer 只接管审批与运行态。客户端离开后禁止新增搜索登记，并释放所有原搜索的指纹。
func (p *appServerGatewayPolicy) stopAgyGlobalListSearches() {
	p.mu.Lock()
	p.agySearchStopped = true
	var histories []appServerGatewayPendingHistoryRequest
	for key, pending := range p.pendingThreads {
		if pending.agySearch != nil {
			histories = append(histories, p.removeAgyGlobalListSearchLocked(key, pending.pendingSeq))
		}
	}
	p.mu.Unlock()
	for _, history := range histories {
		p.releaseHistoryInflight(history)
	}
}

func (p *appServerGatewayPolicy) removeAgyGlobalListSearchLocked(key string, seq uint64) appServerGatewayPendingHistoryRequest {
	pending := p.pendingThreads[key]
	if pending.agySearch == nil || pending.pendingSeq != seq {
		return appServerGatewayPendingHistoryRequest{}
	}
	// 三张表共享原 thread 登记的生命周期，不能按可复用的 RPC id 单独删除。
	delete(p.pendingThreads, key)
	delete(p.pendingClientRequests, key)
	history := p.pendingHistory[key]
	delete(p.pendingHistory, key)
	return history
}

// resolveGlobalListBrowseProjects 判定 browse-root 目录各自归属哪个已登记项目（归属不到
// 时为空 Project）。unsettled 里的目录在等待预算内没有结论：本页对它们既不放行，
// 也不当作不存在。目录都不在 Git 仓库里时不扫描已登记项目。
func (p *appServerGatewayPolicy) resolveGlobalListBrowseProjects(ctx context.Context, paths []string, refreshedProjects []projects.Project) (map[string]projects.Project, map[string]struct{}) {
	projectByPath := map[string]projects.Project{}
	unsettled := map[string]struct{}{}
	if len(paths) == 0 {
		return projectByPath, unsettled
	}
	results := p.router.gatewayGitCommonDirs(ctx, paths)
	var projectByCommonDir map[string]projects.Project
	projectsSettled := true
	for _, result := range results {
		// 未判定的目录之后仍可能属于某个仓库：也要把已登记项目的判定一并发起，
		// 预算用完时它们在后台继续，客户端重取本页时两边都已命中缓存。
		if !result.settled || result.ok {
			projectByCommonDir, projectsSettled = p.authorizedProjectsByGitCommonDirWithSnapshot(ctx, refreshedProjects)
			break
		}
	}
	for index, path := range paths {
		result := results[index]
		switch {
		case !result.settled:
			unsettled[path] = struct{}{}
		case !result.ok:
			projectByPath[path] = projects.Project{}
		case !projectsSettled:
			// 同仓项目没判定全时，按 common-dir 选出的主项目可能不是全量判定下的那个，
			// 查不到也不能当作“仓库未授权”。
			unsettled[path] = struct{}{}
		default:
			projectByPath[path] = projectByCommonDir[result.commonDir]
		}
	}
	return projectByPath, unsettled
}

// authorizedProjectsByGitCommonDir 按 Git common-dir 归并已登记项目。settled=false 表示
// 有项目的 Git 没给出结论：此时查不到归属不能当作“仓库未授权”的证据。
func (p *appServerGatewayPolicy) authorizedProjectsByGitCommonDir(ctx context.Context) (map[string]projects.Project, bool) {
	return p.authorizedProjectsByGitCommonDirWithSnapshot(ctx, nil)
}

func (p *appServerGatewayPolicy) authorizedProjectsByGitCommonDirWithSnapshot(ctx context.Context, refreshedProjects []projects.Project) (map[string]projects.Project, bool) {
	grouped := map[string][]projects.Project{}
	out := map[string]projects.Project{}
	registered := refreshedProjects
	if registered == nil && p.router != nil && p.router.projects != nil {
		// 阶段 A 锁外解析 Git 归属时刷新已登记项目的规范路径，避免配置符号链接改指后仍归属到旧仓库。
		registered = p.router.projects.List()
	}
	paths := make([]string, 0, len(registered))
	for _, project := range registered {
		paths = append(paths, project.RealPath)
	}
	settled := true
	for index, result := range p.router.gatewayGitCommonDirs(ctx, paths) {
		if !result.settled {
			settled = false
		}
		if !result.ok {
			continue
		}
		grouped[result.commonDir] = append(grouped[result.commonDir], registered[index])
	}
	for commonDir, candidates := range grouped {
		if project, ok := selectAuthorizedProjectForGitCommonDir(commonDir, candidates); ok {
			out[commonDir] = project
		}
	}
	return out, settled
}

func selectAuthorizedProjectForGitCommonDir(commonDir string, candidates []projects.Project) (projects.Project, bool) {
	if len(candidates) == 1 {
		return candidates[0], true
	}

	var primary projects.Project
	primaryCount := 0
	for _, project := range candidates {
		// linked worktree 的 .git 是指向 common-dir/worktrees/* 的文件；只有普通
		// 主工作树的 .git 目录（或其目录 symlink）会解析到仓库 common-dir。
		// 多 Project 共仓时据此稳定归属到唯一主项目，缺失或重复主项目仍 fail-closed。
		gitMarker := filepath.Join(project.RealPath, ".git")
		info, err := os.Stat(gitMarker)
		if err != nil || !info.IsDir() {
			continue
		}
		realGitMarker, err := filepath.EvalSymlinks(gitMarker)
		if err != nil || filepath.Clean(realGitMarker) != filepath.Clean(commonDir) {
			continue
		}
		primary = project
		primaryCount++
	}
	if primaryCount != 1 {
		return projects.Project{}, false
	}
	return primary, true
}

func globalThreadSummary(runtimeID string, fields map[string]json.RawMessage) map[string]any {
	safeThread := copyGatewayRawFields(fields,
		"id", "sessionId", "threadId", "parentThreadId", "cwd", "path",
		"name", "preview", "status", "modelProvider", "source", "threadSource",
		"agentNickname", "agentRole", "gitInfo", "createdAt", "updatedAt", "recencyAt",
		"cliVersion",
		"canAcceptDirectInput", "cwdMissing",
		"claudeOwner",
		"externalActivity", "transcriptRevision", "transcriptUpdatedAt",
		"spawnedFromThreadId",
	)
	if runtimeID == appServerRuntimeClaudeID {
		copyClaudeHandoffSummary(safeThread, fields)
	}
	return safeThread
}
