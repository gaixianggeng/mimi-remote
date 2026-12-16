package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

func TestAuthorizedProjectsByGitCommonDirUsesUniquePrimaryProject(t *testing.T) {
	browseRoot := t.TempDir()
	projectDir := filepath.Join(browseRoot, "repository")
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatal(err)
	}
	runGitTestCommand(t, projectDir, "init")
	runGitTestCommand(t, projectDir, "config", "user.email", "mim24@example.invalid")
	runGitTestCommand(t, projectDir, "config", "user.name", "MIM-24")
	if err := os.WriteFile(filepath.Join(projectDir, "README.md"), []byte("mim24\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGitTestCommand(t, projectDir, "add", "README.md")
	runGitTestCommand(t, projectDir, "commit", "-m", "initial")

	configuredWorktreeA := filepath.Join(browseRoot, "configured-worktree-a")
	configuredWorktreeB := filepath.Join(browseRoot, "configured-worktree-b")
	externalWorktree := filepath.Join(browseRoot, "external-worktree")
	for index, worktree := range []string{configuredWorktreeA, configuredWorktreeB, externalWorktree} {
		runGitTestCommand(t, projectDir, "worktree", "add", "-b", fmt.Sprintf("mim24-%d", index), worktree)
	}
	t.Cleanup(func() {
		for _, worktree := range []string{configuredWorktreeA, configuredWorktreeB, externalWorktree} {
			_ = exec.Command("git", "-C", projectDir, "worktree", "remove", "--force", worktree).Run()
		}
	})

	newPolicy := func(t *testing.T, configured []config.ProjectConfig) *appServerGatewayPolicy {
		t.Helper()
		registry, err := projects.NewRegistry(configured)
		if err != nil {
			t.Fatal(err)
		}
		return &appServerGatewayPolicy{
			router: &Router{
				cfg:      config.Config{BrowseRoots: []string{browseRoot}},
				projects: registry,
			},
		}
	}
	projectConfigs := []config.ProjectConfig{
		{ID: "root", Name: "Root", Path: projectDir},
		{ID: "worktree-a", Name: "Worktree A", Path: configuredWorktreeA},
		{ID: "worktree-b", Name: "Worktree B", Path: configuredWorktreeB},
	}
	policy := newPolicy(t, projectConfigs)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	projectByCommonDir, settled := policy.authorizedProjectsByGitCommonDir(ctx)
	if !settled {
		t.Fatal("项目 Git 归属应在预算内判定完")
	}
	commonDir, ok := gitCommonDirectory(ctx, externalWorktree)
	if !ok {
		t.Fatal("外部 Worktree 应能解析 Git 共享目录")
	}
	got, ok := projectByCommonDir[commonDir]
	if !ok || got.ID != "root" {
		t.Fatalf("同仓多个 Project 必须稳定映射到唯一主工作树项目，got=%+v ok=%v", got, ok)
	}

	t.Run("multiple worktrees without primary fail closed", func(t *testing.T) {
		ambiguous := newPolicy(t, projectConfigs[1:])
		if got, _ := ambiguous.authorizedProjectsByGitCommonDir(ctx); len(got) != 0 {
			t.Fatalf("缺少主工作树时不得猜测 Project 归属：%+v", got)
		}
	})
	t.Run("duplicate primary project IDs fail closed", func(t *testing.T) {
		duplicate := newPolicy(t, []config.ProjectConfig{
			{ID: "root-a", Name: "Root A", Path: projectDir},
			{ID: "root-b", Name: "Root B", Path: projectDir},
			projectConfigs[1],
		})
		if got, _ := duplicate.authorizedProjectsByGitCommonDir(ctx); len(got) != 0 {
			t.Fatalf("同一路径重复配置为多个 Project 时不得猜测归属：%+v", got)
		}
	})
}

func TestAppServerGatewayGlobalDiscoveryFiltersByRepositoryAndUsesOpaquePaging(t *testing.T) {
	relaxGlobalListGitWait(t)
	browseRoot := t.TempDir()
	var projectDir string
	var externalWorktree string
	var secondExternalWorktree string
	var symlinkedWorktree string
	var otherRepo string
	var deletedWorktree string
	var listPage atomic.Int64

	upstreamURL, received, _ := fakeAppServerUpstream(t, func(conn *websocket.Conn, _ int, payload []byte) {
		var frame struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params map[string]any  `json:"params"`
		}
		if err := json.Unmarshal(payload, &frame); err != nil {
			t.Errorf("fake upstream 收到无效 JSON：%v", err)
			return
		}
		switch frame.Method {
		case "thread/list":
			if listPage.Add(1) == 1 {
				_ = conn.WriteJSON(map[string]any{
					"jsonrpc": "2.0",
					"id":      json.RawMessage(frame.ID),
					"result": map[string]any{
						"data": []any{
							map[string]any{
								"id": "thread-root", "cwd": projectDir, "name": "Root",
								"canAcceptDirectInput": true,
								"claudeOwner":          map[string]any{"entrypoint": "cli", "status": "busy", "pid": 4242},
								"spawnedFromThreadId":  "thread-desktop-parent",
								"secretUpstreamField":  "must-not-leak",
							},
							map[string]any{
								"id": "thread-root-child", "cwd": projectDir, "name": "Root child",
								"parentThreadId": "thread-root", "canAcceptDirectInput": true,
							},
							map[string]any{
								"id": "thread-external", "cwd": externalWorktree, "name": "External",
								"parentThreadId": "thread-root", "agentNickname": "worker-a",
								"agentRole": "worker", "sessionId": "session-a",
								"canAcceptDirectInput": true,
							},
							map[string]any{
								"id": "thread-symlink", "cwd": symlinkedWorktree, "name": "Symlink",
							},
							map[string]any{
								"id": "thread-second-worktree", "cwd": secondExternalWorktree, "name": "Second",
							},
							map[string]any{"id": "thread-other", "cwd": otherRepo, "name": "Other repo"},
							map[string]any{"id": "thread-deleted", "cwd": deletedWorktree, "name": "Deleted"},
							map[string]any{"id": "thread-relative", "cwd": "relative/path", "name": "Relative"},
						},
						"nextCursor": "upstream-secret-cursor",
						"private":    "must-not-pass-through",
					},
				})
			} else {
				if got, _ := frame.Params["cursor"].(string); got != "upstream-secret-cursor" {
					t.Errorf("gateway 必须把连接级 opaque cursor 还原为 upstream cursor，got=%q", got)
				}
				_ = conn.WriteJSON(map[string]any{
					"jsonrpc": "2.0",
					"id":      json.RawMessage(frame.ID),
					"result": map[string]any{
						"data":       []any{},
						"nextCursor": nil,
					},
				})
			}
		case "thread/read":
			_ = conn.WriteJSON(map[string]any{
				"jsonrpc": "2.0",
				"id":      json.RawMessage(frame.ID),
				"result": map[string]any{
					"thread": map[string]any{
						"id": "thread-external", "cwd": externalWorktree,
						"parentThreadId": "thread-root", "canAcceptDirectInput": true,
					},
				},
			})
		}
	})
	handler, dir := appServerGatewayRouterFixtureWithConfig(t, upstreamURL, func(cfg *config.Config) {
		cfg.BrowseRoots = []string{browseRoot}
	})
	projectDir = dir

	runGitTestCommand(t, projectDir, "init")
	runGitTestCommand(t, projectDir, "config", "user.email", "mim24@example.invalid")
	runGitTestCommand(t, projectDir, "config", "user.name", "MIM-24")
	if err := os.WriteFile(filepath.Join(projectDir, "README.md"), []byte("mim24\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGitTestCommand(t, projectDir, "add", "README.md")
	runGitTestCommand(t, projectDir, "commit", "-m", "initial")

	externalWorktree = filepath.Join(browseRoot, "codex-external-worktree")
	runGitTestCommand(t, projectDir, "worktree", "add", "-b", "mim24-external", externalWorktree)
	t.Cleanup(func() {
		_ = exec.Command("git", "-C", projectDir, "worktree", "remove", "--force", externalWorktree).Run()
	})
	symlinkedWorktree = filepath.Join(browseRoot, "codex-external-link")
	if err := os.Symlink(externalWorktree, symlinkedWorktree); err != nil {
		t.Fatal(err)
	}
	secondExternalWorktree = filepath.Join(browseRoot, "codex-second-worktree")
	runGitTestCommand(t, projectDir, "worktree", "add", "-b", "mim24-second", secondExternalWorktree)
	t.Cleanup(func() {
		_ = exec.Command("git", "-C", projectDir, "worktree", "remove", "--force", secondExternalWorktree).Run()
	})

	deletedWorktree = filepath.Join(browseRoot, "deleted-worktree")
	runGitTestCommand(t, projectDir, "worktree", "add", "-b", "mim24-deleted", deletedWorktree)
	runGitTestCommand(t, projectDir, "worktree", "remove", "--force", deletedWorktree)

	otherRepo = filepath.Join(browseRoot, "unrelated-repository")
	if err := os.MkdirAll(otherRepo, 0o755); err != nil {
		t.Fatal(err)
	}
	runGitTestCommand(t, otherRepo, "init")

	server := httptest.NewServer(handler)
	defer server.Close()
	conn := dialAuthedGateway(t, server.URL)
	defer conn.Close()

	if err := conn.WriteJSON(map[string]any{
		"id": 700, "method": "thread/list",
		"params": map[string]any{
			"limit":       50,
			"sortKey":     "updated_at",
			"sourceKinds": []any{"cli", "vscode", "appServer", "subAgent"},
		},
	}); err != nil {
		t.Fatal(err)
	}
	firstRequest := readUpstreamFrame(t, received)
	if bytes.Contains(firstRequest, []byte(`"cwd"`)) {
		t.Fatalf("受控全局发现不能伪造 cwd：%s", firstRequest)
	}
	if !bytes.Contains(firstRequest, []byte(`"sourceKinds":["cli","vscode","appServer","subAgent"]`)) {
		t.Fatalf("受控全局发现必须显式包含 Codex 派发的 subAgent 来源：%s", firstRequest)
	}

	firstResponse := readGatewayRaw(t, conn)
	if bytes.Contains(firstResponse, []byte("upstream-secret-cursor")) ||
		bytes.Contains(firstResponse, []byte("must-not-pass-through")) {
		t.Fatalf("gateway 不得原样下发 upstream cursor 或未知字段：%s", firstResponse)
	}
	var response struct {
		Result struct {
			Data []struct {
				ID                   string         `json:"id"`
				CWD                  string         `json:"cwd"`
				ParentThreadID       string         `json:"parentThreadId"`
				AgentNickname        string         `json:"agentNickname"`
				AgentRole            string         `json:"agentRole"`
				SessionID            string         `json:"sessionId"`
				CanAcceptDirectInput *bool          `json:"canAcceptDirectInput"`
				ClaudeOwner          map[string]any `json:"claudeOwner"`
				SpawnedFromThreadID  string         `json:"spawnedFromThreadId"`
				SecretUpstreamField  string         `json:"secretUpstreamField"`
				MimiRemote           struct {
					ProjectID string `json:"projectId"`
					ReadOnly  bool   `json:"readOnly"`
				} `json:"mimiRemote"`
			} `json:"data"`
			NextCursor string `json:"nextCursor"`
		} `json:"result"`
	}
	if err := json.Unmarshal(firstResponse, &response); err != nil {
		t.Fatal(err)
	}
	if len(response.Result.Data) != 5 {
		t.Fatalf("仅应保留项目根与同仓库多个外部 Worktree（含 symlink），got=%s", firstResponse)
	}
	byID := map[string]struct {
		readOnly bool
		canInput *bool
	}{}
	for _, item := range response.Result.Data {
		if item.MimiRemote.ProjectID != "demo" {
			t.Fatalf("安全结果必须绑定授权 project，got=%+v", item)
		}
		byID[item.ID] = struct {
			readOnly bool
			canInput *bool
		}{item.MimiRemote.ReadOnly, item.CanAcceptDirectInput}
		if item.ID == "thread-external" &&
			(item.ParentThreadID != "thread-root" || item.AgentNickname != "worker-a" ||
				item.AgentRole != "worker" || item.SessionID != "session-a") {
			t.Fatalf("子会话稳定元数据必须保留：%+v", item)
		}
	}
	if external := byID["thread-external"]; !external.readOnly ||
		external.canInput == nil || *external.canInput {
		t.Fatalf("外部 Worktree 会话必须 fail-closed 为只读：%+v", external)
	}
	if root := byID["thread-root"]; root.readOnly || root.canInput == nil || !*root.canInput {
		t.Fatalf("项目根顶层 thread 应保留显式写能力：%+v", root)
	}
	for _, item := range response.Result.Data {
		if item.ID != "thread-root" {
			continue
		}
		// Claude bridge 的持有方摘要要原样透传给 App 做"正在 Mac 上运行"提示；
		// 白名单之外的上游字段仍然必须被裁掉。
		if item.ClaudeOwner["entrypoint"] != "cli" || item.ClaudeOwner["status"] != "busy" {
			t.Fatalf("claudeOwner 必须透传：%+v", item.ClaudeOwner)
		}
		if item.SecretUpstreamField != "" {
			t.Fatalf("白名单外字段不得透传：%s", item.SecretUpstreamField)
		}
		// 派生来源只用于分组展示，必须透传，且不能让父会话或自身变成只读。
		if item.SpawnedFromThreadID != "thread-desktop-parent" {
			t.Fatalf("spawnedFromThreadId 必须透传：%+v", item)
		}
	}
	if child := byID["thread-root-child"]; !child.readOnly || child.canInput == nil || *child.canInput {
		t.Fatalf("显式 parent 子 Thread 即使声明可输入也必须保持只读：%+v", child)
	}
	if !strings.HasPrefix(response.Result.NextCursor, "mimi_") {
		t.Fatalf("分页 cursor 必须是当前连接生成的 opaque token：%q", response.Result.NextCursor)
	}

	foreignConn := dialAuthedGateway(t, server.URL)
	defer foreignConn.Close()
	if err := foreignConn.WriteJSON(map[string]any{
		"id": 708, "method": "thread/list",
		"params": map[string]any{"limit": 50, "cursor": response.Result.NextCursor},
	}); err != nil {
		t.Fatal(err)
	}
	if errFrame := readGatewayError(t, foreignConn); !strings.Contains(errFrame.message, "不属于当前授权连接") {
		t.Fatalf("连接级 opaque cursor 不得跨连接复用：%+v", errFrame)
	}
	assertNoUpstreamFrame(t, received)

	if err := conn.WriteJSON(map[string]any{
		"id": 701, "method": "thread/read",
		"params": map[string]any{"threadId": "thread-external", "includeTurns": true},
	}); err != nil {
		t.Fatal(err)
	}
	_ = readUpstreamFrame(t, received)
	readResponse := readGatewayRaw(t, conn)
	if !bytes.Contains(readResponse, []byte(`"canAcceptDirectInput":false`)) ||
		!bytes.Contains(readResponse, []byte(`"readOnly":true`)) {
		t.Fatalf("thread/read 不得把外部 Worktree 恢复为可写：%s", readResponse)
	}

	if err := conn.WriteJSON(map[string]any{
		"id": 702, "method": "turn/start",
		"params": map[string]any{
			"threadId":          "thread-external",
			"cwd":               externalWorktree,
			"input":             []any{map[string]any{"type": "text", "text": "must be rejected"}},
			"approvalPolicy":    "on-request",
			"approvalsReviewer": "user",
			"sandboxPolicy": map[string]any{
				"type": "workspaceWrite", "writableRoots": []string{externalWorktree}, "networkAccess": false,
			},
		},
	}); err != nil {
		t.Fatal(err)
	}
	if errFrame := readGatewayError(t, conn); !strings.Contains(errFrame.message, "只读子会话") {
		t.Fatalf("只读子 Thread 必须阻止 turn/start：%+v", errFrame)
	}
	assertNoUpstreamFrame(t, received)

	readOnlyMutations := []map[string]any{
		{
			"id": 704, "method": "thread/name/set",
			"params": map[string]any{"threadId": "thread-external", "name": "must be rejected"},
		},
		{
			"id": 705, "method": "thread/archive",
			"params": map[string]any{"threadId": "thread-external"},
		},
		{
			"id": 706, "method": "turn/interrupt",
			"params": map[string]any{"threadId": "thread-external", "turnId": "turn-running"},
		},
		{
			"id": 707, "method": "thread/fork",
			"params": map[string]any{
				"threadId": "thread-external", "cwd": externalWorktree,
				"approvalPolicy": "on-request", "approvalsReviewer": "user",
				"sandbox": "danger-full-access",
			},
		},
	}
	for _, request := range readOnlyMutations {
		if err := conn.WriteJSON(request); err != nil {
			t.Fatal(err)
		}
		if errFrame := readGatewayError(t, conn); !strings.Contains(errFrame.message, "只读子会话") {
			t.Fatalf("%s 必须被只读边界阻止：%+v", request["method"], errFrame)
		}
		assertNoUpstreamFrame(t, received)
	}

	if err := conn.WriteJSON(map[string]any{
		"id": 703, "method": "thread/list",
		"params": map[string]any{"limit": 50, "cursor": response.Result.NextCursor},
	}); err != nil {
		t.Fatal(err)
	}
	secondRequest := readUpstreamFrame(t, received)
	if bytes.Contains(secondRequest, []byte(response.Result.NextCursor)) ||
		!bytes.Contains(secondRequest, []byte("upstream-secret-cursor")) {
		t.Fatalf("upstream 只能看到还原后的原始 cursor：%s", secondRequest)
	}
	secondResponse := readGatewayRaw(t, conn)
	if !bytes.Contains(secondResponse, []byte(`"nextCursor":null`)) {
		t.Fatalf("末页应稳定返回 null cursor：%s", secondResponse)
	}
}

func TestReceiverThreadIDsMatchPagedAndLiveSubagentEvents(t *testing.T) {
	raw := json.RawMessage(`{"id":"parent","turns":[{"items":[
		{"type":"subAgentActivity","kind":"started","agentThreadId":"child"},
		{"type":"subAgentActivity","kind":"completed","agentThreadId":" padded "},
		{"type":"dynamicToolCall","arguments":{"type":"subAgentActivity","agentThreadId":"unrelated"}},
		{"type":"collabAgentToolCall","senderThreadId":"parent","receiverThreadIds":["second","second","parent","swarm-pending:worker"]},
        {"type":"collabAgentToolCall","senderThreadId":"other","receiverThreadIds":["other-child"]},
        {"type":"collabAgentToolCall","senderThreadId":null,"receiverThreadIds":["null-sender"]},
        {"type":"collabAgentToolCall","senderThreadId":" parent ","receiverThreadIds":["padded-sender"]},
        {"type":"subAgentActivity","agentThreadId":"swarm-pending:activity"}
	]}]}`)
	var page appServerGatewayThreadWire
	if err := json.Unmarshal(raw, &page); err != nil {
		t.Fatal(err)
	}
	var payload map[string]json.RawMessage
	if err := json.Unmarshal(raw, &payload); err != nil {
		t.Fatal(err)
	}
	turnsPage := json.RawMessage(fmt.Sprintf(`{"data":%s,"nextCursor":"more"}`, payload["turns"]))
	for path, ids := range map[string][]string{
		"thread/list":       receiverThreadIDsFromWireTurns(page.Turns, page.ID),
		"thread/read":       receiverThreadIDsFromJSON(raw, "parent"),
		"thread/turns/list": receiverThreadIDsFromJSON(turnsPage, "parent"),
	} {
		t.Run(path, func(t *testing.T) {
			related := relatedThreadsForParent(ids, "parent", "codex", "/project", "project")
			if len(related) != 2 || related[0].id != "child" || related[1].id != "second" {
				t.Fatalf("只接受条目本身的合法子关系，得到 %v", ids)
			}
			for _, child := range related {
				if !child.readOnlySubagent || !child.readOnly || child.canAcceptDirectInput {
					t.Fatalf("关系只能授予只读能力：%+v", child)
				}
			}
		})
	}
}

func TestRelatedThreadRegistrationIgnoresUntrustedContentAndSelfReferences(t *testing.T) {
	policy, _ := newCodexInboundPolicyForTest(t)
	for _, frame := range []string{
		`{"method":"item/completed","params":{"threadId":"allowed","item":{"type":"dynamicToolCall","arguments":{"type":"subAgentActivity","agentThreadId":"nested"}}}}`,
		`{"method":"item/started","params":{"threadId":"allowed","item":{"type":"subAgentActivity","agentThreadId":" padded "}}}`,
		`{"method":"item/completed","params":{"threadId":"allowed","item":{"type":"collabAgentToolCall","receiverThreadIds":["allowed","swarm-pending:member"]}}}`,
		`{"method":"item/started","params":{"threadId":"allowed","item":{"type":"collabAgentToolCall","senderThreadId":"another","receiverThreadIds":["untrusted"]}}}`,
	} {
		if _, forward, err := policy.observeUpstreamFrame(websocket.TextMessage, []byte(frame)); !forward || err != nil {
			t.Fatalf("授权父会话仍应收到事件：forward=%v err=%v", forward, err)
		}
	}
	for _, id := range []string{"padded", "nested", "swarm-pending:member", "untrusted"} {
		if _, ok := policy.allowedThread(id); ok {
			t.Fatalf("非成员不得注册 %q", id)
		}
	}
	if parent, ok := policy.allowedThread("allowed"); !ok || parent.readOnlySubagent {
		t.Fatal("自身引用不得改变父会话权限")
	}
}

func TestReceiverThreadIDsOnlyComeFromCollabAgentToolCalls(t *testing.T) {
	raw := json.RawMessage(`{
		"thread": {
			"turns": [{
				"items": [
					{
						"id": "tool-item-is-not-a-thread",
						"type": "collabAgentToolCall",
						"receiverThreadIds": ["child-a", "child-b", "child-a", " padded-child "],
						"agentsStates": {
							"child-a": {"status": "running"},
							"child-b": {"status": "completed"}
						}
					},
					{
						"id": "activity-child",
						"type": "subAgentActivity",
						"kind": "started",
						"agentThreadId": "child-from-activity",
						"agentPath": "worker"
					},
					{
						"id": "ordinary-item",
						"type": "commandExecution",
						"receiverThreadIds": ["must-not-be-authorized"]
					}
				]
			}]
		}
	}`)
	related := relatedThreadsForParent(
		receiverThreadIDsFromJSON(raw, "parent"),
		"parent",
		"codex",
		"/authorized/repository",
		"project-demo",
	)
	if len(related) != 3 || related[0].id != "child-a" || related[1].id != "child-b" || related[2].id != "child-from-activity" {
		t.Fatalf("receiverThreadIds 与 subAgentActivity.agentThreadId 应一并登记并去重，got=%+v", related)
	}
	for _, thread := range related {
		if thread.id == "tool-item-is-not-a-thread" || thread.id == "must-not-be-authorized" ||
			thread.id == "padded-child" || thread.id == " padded-child " || thread.id == "activity-child" {
			t.Fatalf("tool item id 或非 collab item receiver 不得成为 Thread ID：%+v", related)
		}
		if !thread.directInputKnown || thread.canAcceptDirectInput || !thread.readOnly {
			t.Fatalf("receiver 子 Thread 未返回 capability 时必须只读：%+v", thread)
		}
	}
}

func TestReceiverReadOnlyAuthorizationCannotBeUpgradedByThreadRead(t *testing.T) {
	policy := &appServerGatewayPolicy{
		runtimeID: "codex",
		allowedThreads: map[string]appServerGatewayAllowedThread{
			"child-a": {
				id: "child-a", runtimeID: "codex", cwd: "/repo", scopeID: "repo",
				directInputKnown: true, canAcceptDirectInput: false, readOnly: true,
			},
		},
	}
	normalized, ok := policy.normalizeAllowedThread(appServerGatewayAllowedThread{
		id: "child-a", runtimeID: "codex", cwd: "/repo", scopeID: "repo",
		directInputKnown: true, canAcceptDirectInput: true,
	})
	if !ok || !normalized.readOnly || !normalized.directInputKnown || normalized.canAcceptDirectInput {
		t.Fatalf("thread/read 不得升级父侧 receiver 的只读授权：%+v", normalized)
	}
}

func TestReadOnlyThreadResponseRejectsReceiverOutsideParentScope(t *testing.T) {
	projectDir := t.TempDir()
	outsideDir := t.TempDir()
	registry, err := projects.NewRegistry([]config.ProjectConfig{{
		ID: "demo", Name: "Demo", Path: projectDir,
	}})
	if err != nil {
		t.Fatal(err)
	}
	router := &Router{cfg: config.Config{}, projects: registry}
	scope, ok := router.gatewayScopeForPath(projectDir)
	if !ok {
		t.Fatal("测试项目必须能解析授权作用域")
	}
	policy := &appServerGatewayPolicy{
		router:         router,
		runtimeID:      "codex",
		pendingThreads: map[string]appServerGatewayPendingThreadRequest{},
		allowedThreads: map[string]appServerGatewayAllowedThread{
			"child-outside": {
				id: "child-outside", runtimeID: "codex", cwd: scope.realPath, scopeID: scope.id,
				directInputKnown: true, canAcceptDirectInput: false, readOnly: true,
			},
		},
	}
	id := json.RawMessage("801")
	if err := policy.rememberPendingThreadRequest(&id, appServerGatewayPendingThreadRequest{
		method: "thread/read", threadID: "child-outside", cwd: scope.realPath, scopeID: scope.id,
	}); err != nil {
		t.Fatal(err)
	}
	payload := []byte(fmt.Sprintf(
		`{"id":801,"result":{"thread":{"id":"child-outside","cwd":%q,"parentThreadId":"parent","canAcceptDirectInput":false,"turns":[{"items":[{"type":"agentMessage","text":"must-not-leak"}]}]}}}`,
		outsideDir,
	))
	_, forward, policyErr := policy.observeUpstreamFrame(websocket.TextMessage, payload)
	if forward || policyErr == nil {
		t.Fatalf("跨作用域子 Thread 正文必须被阻断：forward=%v err=%+v", forward, policyErr)
	}
	if policyErr.data["reason"] != "thread_read_scope_mismatch" ||
		!strings.Contains(policyErr.message, "不在授权作用域") {
		t.Fatalf("跨作用域错误必须可诊断且不泄露正文：%+v", policyErr)
	}
}

func TestGatewaySubagentItemsPageOnlyTrustsRequestedTurnItemSlot(t *testing.T) {
	policy, _ := newCodexInboundPolicyForTest(t)
	request := []byte(`{"id":42,"method":"thread/items/list","params":{"threadId":"allowed","turnId":"t","limit":10}}`)
	if _, err := policy.validateClientFrame(websocket.TextMessage, request); err != nil {
		t.Fatal(err)
	}
	response := []byte(`{"id":42,"result":{"data":[
		{"turnId":"t","item":{"id":"a","type":"subAgentActivity","agentThreadId":"worker"}},
		{"turnId":"t","item":{"id":"c","type":"collabAgentToolCall","senderThreadId":"allowed","receiverThreadIds":["real","swarm-pending:id"]}},
        {"turnId":"t","item":{"id":"d","type":"collabAgentToolCall","senderThreadId":"other","receiverThreadIds":["foreign"]}},
        {"turnId":"t","item":{"id":"b","type":"commandExecution","arguments":{"type":"subAgentActivity","agentThreadId":"nested"}}}
	],"nextCursor":null}}`)
	if _, forward, err := policy.observeUpstreamFrame(websocket.TextMessage, response); err != nil || !forward {
		t.Fatalf("items page rejected: %v", err)
	}
	if worker, ok := policy.allowedThread("worker"); !ok || !worker.readOnlySubagent || worker.canAcceptDirectInput {
		t.Fatalf("missing read-only member: %+v", worker)
	}
	if worker, ok := policy.allowedThread("real"); !ok || !worker.readOnlySubagent || worker.canAcceptDirectInput {
		t.Fatalf("expected read-only receiver: %+v", worker)
	}
	for _, id := range []string{"nested", "foreign", "swarm-pending:id"} {
		if _, ok := policy.allowedThread(id); ok {
			t.Fatalf("untrusted receiver %q was registered", id)
		}
	}
	if ids := receiverThreadIDsFromItemEntries(json.RawMessage(`{"data":[{"turnId":"other","item":{"id":"a","type":"subAgentActivity","agentThreadId":"bad"}}]}`), "t", "allowed"); len(ids) != 0 {
		t.Fatal("unexpected turn granted a member")
	}
}

func TestGatewaySubagentResolutionDoesNotConsumeOtherOwnersOrAliases(t *testing.T) {
	policy, _ := newCodexInboundPolicyForTest(t)
	number, text := json.RawMessage("5"), json.RawMessage(`"5"`)
	remember := func(id *json.RawMessage, owner string) error {
		return policy.rememberPendingServerRequest(id, "item/commandExecution/requestApproval",
			json.RawMessage(fmt.Sprintf(`{"threadId":%q,"itemId":"5"}`, owner)))
	}
	if err := remember(&number, "allowed"); err != nil {
		t.Fatal(err)
	}
	if err := remember(&text, "worker"); err != nil {
		t.Fatal(err)
	}
	resolve := func(raw string) {
		policy.clearPendingServerRequestsForNotification(&appServerGatewayFrame{Method: "serverRequest/resolved", Params: json.RawMessage(raw)})
	}
	resolve(`{"threadId":"worker","requestId":5,"itemId":"5"}`)
	if pending, ok := policy.pendingServerRequest(&number); !ok || pending.threadID != "allowed" {
		t.Fatal("other owner cleared the parent")
	}
	resolve(`{"threadId":"allowed","requestId":5,"itemId":"5","approvalId":"5"}`)
	if _, ok := policy.pendingServerRequest(&number); ok {
		t.Fatal("RPC still pending")
	}
	if _, ok := policy.pendingServerRequest(&text); !ok {
		t.Fatal("item alias cleared another RPC")
	}
	resolve(`{"threadId":"worker","itemId":"5"}`)
	if _, ok := policy.pendingServerRequest(&text); ok {
		t.Fatal("unique legacy alias should resolve")
	}
}

func TestGatewaySubagentSubmittedRequestAllowsOneUnscopedAckOnly(t *testing.T) {
	policy, _ := newCodexInboundPolicyForTest(t)
	request := []byte(`{"id":42,"method":"item/commandExecution/requestApproval","params":{"threadId":"allowed","itemId":"same","command":"ls"}}`)
	if _, forward, err := policy.observeUpstreamFrame(websocket.TextMessage, request); err != nil || !forward {
		t.Fatal(err)
	}
	reply := []byte(`{"id":42,"result":{"decision":"decline"}}`)
	if _, err := policy.validateClientFrame(websocket.TextMessage, reply); err != nil {
		t.Fatal(err)
	}
	if _, err := policy.validateClientFrame(websocket.TextMessage, reply); err == nil {
		t.Fatal("decision sent twice")
	}
	for _, tc := range []struct {
		raw   string
		allow bool
	}{
		{`{"requestId":42,"threadId":"outside"}`, false},
		{`{"requestId":"42"}`, false},
		{`{"requestId":42}`, true},
		{`{"requestId":42}`, false},
	} {
		event := []byte(`{"method":"serverRequest/resolved","params":` + tc.raw + `}`)
		if _, forward, err := policy.observeUpstreamFrame(websocket.TextMessage, event); err != nil || forward != tc.allow {
			t.Fatalf("ack %s forward=%v err=%v", tc.raw, forward, err)
		}
	}
}

func TestGatewaySubagentIndependentQuestionSurvivesTurnEnd(t *testing.T) {
	policy, _ := newCodexInboundPolicyForTest(t)
	id := json.RawMessage("17")
	err := policy.rememberPendingServerRequest(&id, "mcpServer/elicitation/request", json.RawMessage(`{"threadId":"allowed","mode":"url"}`))
	if err != nil {
		t.Fatal(err)
	}
	frame := &appServerGatewayFrame{Method: "turn/completed", Params: json.RawMessage(`{"threadId":"allowed","turnId":"other"}`)}
	policy.clearPendingServerRequestsForNotification(frame)
	if _, ok := policy.pendingServerRequest(&id); !ok {
		t.Fatal("unrelated turn cleared independent request")
	}
	frame.Method = "thread/closed"
	policy.clearPendingServerRequestsForNotification(frame)
	if _, ok := policy.pendingServerRequest(&id); ok {
		t.Fatal("closed session kept request")
	}
}

func TestGatewaySubagentConflictingRPCNeverAnswersOrReplaysChangedCommand(t *testing.T) {
	up := newBrokerUpstream(t)
	server, router := brokerTestServer(t, up.url, true)
	client := brokerDial(t, server, brokerTestSession)
	upstream := up.accept(t)
	up.emit(t, upstream, brokerTurnStartedFrame)
	readFrameWithMethod(t, client, "turn/started", 3*time.Second)
	up.emit(t, upstream, brokerApprovalFrame)
	readFrameWithMethod(t, client, "execCommandApproval", 3*time.Second)
	broker := waitForBroker(t, router, brokerTestSession, true)
	up.emit(t, upstream, brokerApprovalFrame)
	up.emit(t, upstream, strings.Replace(brokerApprovalFrame, `"ls"`, `"pwd"`, 1))
	select {
	case <-up.closed:
	case <-time.After(3 * time.Second):
		t.Fatal("conflicting decision target must invalidate stream")
	}
	if broker.pendingCount() != 0 {
		t.Fatal("conflict survived reconnect")
	}
	for len(up.frames) > 0 {
		raw := <-up.frames
		if bytes.Contains(raw, []byte("approval-1")) {
			t.Fatalf("gateway replied to ambiguous id: %s", raw)
		}
	}
}

func TestClaudeMemberHandlesNeverGrantRelatedThreadReads(t *testing.T) {
	const item = `{"type":"collabAgentToolCall","id":"call","senderThreadId":"allowed","receiverThreadIds":["subagent-call","other"]}`
	policy, _ := newCodexInboundPolicyForTest(t)
	policy.runtimeID = appServerRuntimeClaudeID
	policy.allowRelatedThreadsFromNotification("item/started", json.RawMessage(`{"threadId":"allowed","item":`+item+"}"))
	for _, id := range []string{"subagent-call", "other"} {
		if _, ok := policy.allowedThread(id); ok {
			t.Fatalf("live receiver granted a thread read for %s", id)
		}
	}
	for _, ids := range [][]string{
		receiverThreadIDsFromJSON(json.RawMessage(`{"turns":[{"items":[`+item+`]}]}`), "allowed"),
		receiverThreadIDsFromJSON(json.RawMessage(`{"data":[{"items":[`+item+`]}]}`), "allowed"),
		receiverThreadIDsFromItemEntries(json.RawMessage(`{"data":[{"turnId":"t","item":`+item+`}]}`), "t", "allowed"),
	} {
		if len(ids) != 2 {
			t.Fatalf("fixture did not deliver both receivers: %v", ids)
		}
		if got := relatedThreadsForParent(ids, "allowed", "claude", "/project", "project"); len(got) != 0 {
			t.Fatalf("history granted Claude member handles: %v", got)
		}
	}
}
