package httpapi

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
	"github.com/gaixianggeng/mimi-remote/internal/protocolcontract"
	"github.com/gorilla/websocket"
)

type a2uiFixture struct {
	testServer
	runtimeID string
	policy    *appServerGatewayPolicy
	conn      *websocket.Conn
	unbind    func()
	workspace string
	filePath  string
	binding   string
}

func newA2UIFixture(t *testing.T, runtimeID string, customize func(*config.Config)) a2uiFixture {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("verified workspace artifact reads require O_NOFOLLOW file handles")
	}
	home := t.TempDir()
	s := newTestServerWithConfig(t, func(cfg *config.Config) {
		cfg.AppServer.Transport = "local"
		cfg.Codex.Env["CODEX_HOME"] = home
		cfg.Claude.Enabled = true
		cfg.Agy.Enabled = true
		if customize != nil {
			customize(cfg)
		}
	})
	root, err := filepath.EvalSymlinks(s.router.cfg.Projects[0].Path)
	if err != nil {
		t.Fatal(err)
	}
	filePath := filepath.Join(root, "ui", "dashboard.a2ui.jsonl")
	if err := os.MkdirAll(filepath.Dir(filePath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filePath, []byte(`{"surfaceUpdate":{"surfaceId":"s1"}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	p := newAppServerGatewayPolicy(s.router, runtimeID)
	t.Cleanup(p.close)
	p.allowThread(appServerGatewayAllowedThread{
		id:        "thread-a2ui",
		cwd:       root,
		scopeID:   "demo",
		runtimeID: runtimeID,
	})
	conn := &websocket.Conn{}
	req := authedRequest(t, http.MethodGet, "/api/app-server/ws?runtime="+runtimeID, nil)
	binding := strings.Repeat("cd", 32)
	req.Header.Set(htmlBindingHeader, binding)
	req.Header.Set(artifactCapabilitiesHeader, htmlArtifactCapability+","+a2uiArtifactCapability)
	unbind := s.router.bindHTMLClient(conn, req)
	t.Cleanup(unbind)
	return a2uiFixture{
		testServer: s,
		runtimeID:  runtimeID,
		policy:     p,
		conn:       conn,
		unbind:     unbind,
		workspace:  root,
		filePath:   filePath,
		binding:    binding,
	}
}

func a2uiAssistantItem(runtimeID, text string) map[string]any {
	item := map[string]any{
		"id":   "msg-1",
		"type": "agentMessage",
		"text": text,
	}
	if runtimeID == appServerRuntimeCodexID {
		item["phase"] = "final_answer"
	} else {
		// Claude Code 和 Antigravity 实际发出的 agentMessage 均不带 final_answer，phase 为 null。
		item["phase"] = nil
	}
	return item
}

func a2uiItemCompletedNotification(runtimeID, threadID, turnID string, item map[string]any) []byte {
	payload, _ := json.Marshal(map[string]any{
		"method": "item/completed",
		"params": map[string]any{
			"threadId": threadID,
			"turnId":   turnID,
			"item":     item,
		},
	})
	return payload
}

func (f a2uiFixture) project(t *testing.T, payload []byte) ([]byte, []htmlBlock, func(bool)) {
	t.Helper()
	decision := f.policy.observeUpstreamFrameDecision(websocket.TextMessage, payload)
	if decision.releasePins != nil {
		defer decision.releasePins(0)
	}
	if !decision.forward || decision.policyErr != nil {
		t.Fatalf("expected authorized frame, forward=%t err=%+v", decision.forward, decision.policyErr)
	}
	data, finish := f.policy.prepareHTMLDelivery(f.conn, f.policy.activeSinkGen(), decision.forwardPayload, decision.artifactHistory)
	var frame struct {
		Presentation struct {
			Blocks []htmlBlock `json:"blocks"`
		} `json:"mimiPresentation"`
	}
	if err := json.Unmarshal(data, &frame); err != nil {
		t.Fatalf("invalid projected frame: %v", err)
	}
	return data, frame.Presentation.Blocks, finish
}

func (f a2uiFixture) live(t *testing.T, text string) htmlBlock {
	t.Helper()
	_, blocks, finish := f.project(t, a2uiItemCompletedNotification(
		f.runtimeID, "thread-a2ui", "turn-1", a2uiAssistantItem(f.runtimeID, text),
	))
	if len(blocks) != 1 || finish == nil {
		t.Fatalf("expected 1 A2UI block and finish callback, got %d blocks (finish=%t)", len(blocks), finish != nil)
	}
	finish(true)
	return blocks[0]
}

func (f a2uiFixture) request(t *testing.T, body any, edit func(*http.Request)) *httptest.ResponseRecorder {
	t.Helper()
	req := authedRequest(t, http.MethodPost, "/api/artifacts/read", body)
	req.Header.Set(htmlBindingHeader, f.binding)
	req.Header.Set(protocolcontract.ClientRevisionHeader, "2")
	req.Header.Set(protocolcontract.MinimumServerRevisionHeader, "1")
	if edit != nil {
		edit(req)
	}
	rec := httptest.NewRecorder()
	f.handler.ServeHTTP(rec, req)
	return rec
}

func TestA2UIArtifactExtractionAndCodeFenceExclusions(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX workspace path extraction is disabled on Windows")
	}
	workspace := "/private/tmp/workspace"
	configured := "/tmp/workspace"
	content := strings.Join([]string{
		"请查看 [仪表盘](./ui/dashboard.a2ui.jsonl) 与 [带空格](<./ui/my panel.a2ui.jsonl>)，还有 [标题版](ui/plan.a2ui.jsonl \"计划\")。",
		"重复链接 [重复](/private/tmp/workspace/ui/dashboard.a2ui.jsonl) 应去重，别名路径 /tmp/workspace/ui/alias.a2ui.jsonl 应归一。",
		"直接 URI：file:///private/tmp/workspace/ui/direct%20uri.a2ui.jsonl。",
		"行内代码标签 [`code label`](./ui/labeled.a2ui.jsonl) 仍为有效链接。",
		// 以下示例都不得提取：
		"行内代码示例 `./ui/inline.a2ui.jsonl`、`[inline](./ui/inline2.a2ui.jsonl)`、``/private/tmp/workspace/ui/inline3.a2ui.jsonl``、```/private/tmp/workspace/ui/inline4.a2ui.jsonl```。",
		"普通正文提及裸相对名 bare-only.a2ui.jsonl 不应触发，远端 [web](https://example.com/a.a2ui.jsonl) 与 [host](file://other/private/tmp/workspace/a.a2ui.jsonl) 不应触发。",
		"禁止逃逸 [up](../escape.a2ui.jsonl)、[nested](ui/../../escape.a2ui.jsonl)、[pct](file:///private/tmp/workspace/%2e%2e/escape.a2ui.jsonl)、[other](/other/a.a2ui.jsonl)、[prefix](/private/tmp/workspace-evil/a.a2ui.jsonl)。",
		"禁止非标准后缀 /private/tmp/workspace/ui/fake.a2ui.jsonl.bak、查询 [q](./ui/q.a2ui.jsonl?v=1)、锚点 [f](./ui/f.a2ui.jsonl#top)、图片 ![img](./ui/img.a2ui.jsonl)、绝对图片 ![img-abs](/private/tmp/workspace/ui/img-abs.a2ui.jsonl)、URI图片 ![img-uri](file:///private/tmp/workspace/ui/img-uri.a2ui.jsonl)、JSON {\"p\":\"/private/tmp/workspace/ui/json.a2ui.jsonl\"}。",
		"禁止 Windows 路径 [win](C:\\repo\\a.a2ui.jsonl) 与 [home](~/a.a2ui.jsonl) 与空主干 [dot](./.a2ui.jsonl)。",
		"> [引用块示例](./ui/quoted.a2ui.jsonl) 和 /private/tmp/workspace/ui/quoted2.a2ui.jsonl",
		"    [缩进代码块](./ui/indented.a2ui.jsonl)",
		"\t/private/tmp/workspace/ui/tab-indented.a2ui.jsonl",
		"```markdown",
		"[围栏内链接](./ui/fenced1.a2ui.jsonl)",
		"/private/tmp/workspace/ui/fenced2.a2ui.jsonl",
		"```",
		"~~~jsonl",
		"[波浪围栏](./ui/tilde.a2ui.jsonl)",
		"~~~",
		"<agent-embed src=\"file:///private/tmp/workspace/ui/embed.a2ui.jsonl\"></agent-embed>",
		"跨行行内代码 `cat",
		"/private/tmp/workspace/ui/multiline-code.a2ui.jsonl` 结束。",
	}, "\n")

	refs := extractA2UIArtifactReferences(content, workspace, configured)
	want := []string{
		"ui/dashboard.a2ui.jsonl",
		"ui/my panel.a2ui.jsonl",
		"ui/plan.a2ui.jsonl",
		"ui/alias.a2ui.jsonl",
		"ui/direct uri.a2ui.jsonl",
		"ui/labeled.a2ui.jsonl",
	}
	if len(refs) != len(want) {
		t.Fatalf("got %d refs %+v, want %d %v", len(refs), refs, len(want), want)
	}
	for i, w := range want {
		if refs[i].relPath != w || refs[i].absPath != filepath.Join(workspace, filepath.FromSlash(w)) {
			t.Fatalf("ref[%d] = %+v, want rel=%q", i, refs[i], w)
		}
	}
}

func TestA2UIArtifactBlockquoteBoundaries(t *testing.T) {
	workspace := t.TempDir()
	const link = "[Panel](./ui/dashboard.a2ui.jsonl)"
	for _, tc := range []struct {
		name   string
		prefix string
		want   int
	}{
		{"lazy continuation", "> Example:\n", 0},
		{"nested and indented continuation", "  > > Example:\r\nmore text\r\n   ", 0},
		{"nonbreaking space", "> Example:\n\u00a0\n", 0},
		{"non-interrupting ordered marker", "> Example:\n2. ", 0},
		{"blank line", "> Example:\n[Sample](./quoted.a2ui.jsonl)\n \t\n", 1},
		{"empty quote", "> Example:\n>\n", 1},
		{"quoted heading", "> # Example\n", 1},
		{"quoted fenced block", "> ~~~text\n> example\n> ~~~\n", 1},
		{"quoted paragraph after fence", "> ~~~\n> code\n> ~~~\n> Example:\n", 0},
		{"new heading", "> Example:\n## ", 1},
		{"new list", "> Example:\n- ", 1},
		{"new ordered list", "> Example:\n1. ", 1},
		{"thematic break", "> Example:\n---\n", 1},
		{"fenced block", "> Example:\n~~~\n[Sample](./code.a2ui.jsonl)\n~~~\n", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			refs := extractA2UIArtifactReferences(tc.prefix+link, workspace, "")
			if len(refs) != tc.want || (tc.want == 1 && refs[0].relPath != "ui/dashboard.a2ui.jsonl") {
				t.Fatalf("got %v, want %d dashboard references", refs, tc.want)
			}
		})
	}
}

func TestA2UIArtifactAuthorizedReadAcrossAllThreeRuntimes(t *testing.T) {
	for _, runtimeID := range []string{appServerRuntimeCodexID, appServerRuntimeClaudeID, appServerRuntimeAgyID} {
		t.Run(runtimeID, func(t *testing.T) {
			f := newA2UIFixture(t, runtimeID, nil)
			prose := "已生成交互卡片：[Dashboard](./ui/dashboard.a2ui.jsonl)"
			data, blocks, finish := f.project(t, a2uiItemCompletedNotification(
				runtimeID, "thread-a2ui", "turn-1", a2uiAssistantItem(runtimeID, prose),
			))
			if len(blocks) != 1 || finish == nil {
				t.Fatalf("expected 1 A2UI block, got %d", len(blocks))
			}
			// A2UI 不改写助手正文，也不在描述块中暴露宿主机绝对路径。
			if !bytes.Contains(data, []byte(prose)) {
				t.Fatalf("expected prose/link preserved in frame: %s", data)
			}
			if bytes.Contains(data, []byte(f.workspace)) {
				t.Fatalf("unexpected absolute workspace path leaked in frame: %s", data)
			}
			b := blocks[0]
			if b.Kind != a2uiArtifactKind || b.ThreadID != "thread-a2ui" || b.TurnID != "turn-1" ||
				b.ItemID != "msg-1" || b.Anchor != 0 || b.RelativePath != "ui/dashboard.a2ui.jsonl" ||
				len(b.BlockID) != 32 || len(b.ArtifactID) != 32 {
				t.Fatalf("unexpected A2UI descriptor: %+v", b)
			}
			finish(true)

			rec := f.request(t, map[string]string{"artifactId": b.ArtifactID}, nil)
			wantBody := `{"surfaceUpdate":{"surfaceId":"s1"}}` + "\n"
			wantSum := sha256.Sum256([]byte(wantBody))
			wantVersion := hex.EncodeToString(wantSum[:])
			if rec.Code != http.StatusOK || rec.Body.String() != wantBody ||
				rec.Header().Get("Content-Type") != "application/octet-stream" ||
				rec.Header().Get("Cache-Control") != "no-store" ||
				rec.Header().Get("X-Mimi-Content-Version") != wantVersion {
				t.Fatalf("unexpected read response: status=%d headers=%v body=%q", rec.Code, rec.Header(), rec.Body.String())
			}

			// knownContentVersion 匹配时返回 204 无响应体。
			unchanged := f.request(t, map[string]string{
				"artifactId":          b.ArtifactID,
				"knownContentVersion": wantVersion,
			}, nil)
			if unchanged.Code != http.StatusNoContent || unchanged.Body.Len() != 0 ||
				unchanged.Header().Get("X-Mimi-Content-Version") != wantVersion ||
				unchanged.Header().Get("Cache-Control") != "no-store" {
				t.Fatalf("expected 204 unchanged response, got status=%d body=%q", unchanged.Code, unchanged.Body.String())
			}

			// 文件更新后相同 knownContentVersion 返回 200 和新版本号。
			v2 := `{"surfaceUpdate":{"surfaceId":"s2"}}` + "\n"
			if err := os.WriteFile(f.filePath, []byte(v2), 0o600); err != nil {
				t.Fatal(err)
			}
			changed := f.request(t, map[string]string{
				"artifactId":          b.ArtifactID,
				"knownContentVersion": wantVersion,
			}, nil)
			if changed.Code != http.StatusOK || changed.Body.String() != v2 ||
				changed.Header().Get("X-Mimi-Content-Version") == wantVersion {
				t.Fatalf("expected 200 with updated content, got status=%d body=%q", changed.Code, changed.Body.String())
			}

			// 所有 4 种历史分页方式都能按稳定 blockId 签发新 artifactId。
			for _, method := range []string{"thread/turns/list", "thread/items/list", "thread/read", "thread/resume"} {
				t.Run(method, func(t *testing.T) {
					params := map[string]any{"threadId": "thread-a2ui"}
					turn := map[string]any{
						"id":     "turn-1",
						"status": "completed",
						"items":  []any{a2uiAssistantItem(runtimeID, prose)},
					}
					result := map[string]any{"nextCursor": nil}
					switch method {
					case "thread/items/list":
						params["turnId"] = "turn-1"
						result["data"] = []any{map[string]any{
							"turnId": "turn-1",
							"item":   a2uiAssistantItem(runtimeID, prose),
						}}
					case "thread/turns/list":
						params["itemsView"] = "full"
						result["data"] = []any{turn}
					case "thread/read":
						params["includeTurns"] = true
						result["thread"] = map[string]any{
							"id":    "thread-a2ui",
							"cwd":   f.router.cfg.Projects[0].Path,
							"turns": []any{turn},
						}
					case "thread/resume":
						params["cwd"] = f.router.cfg.Projects[0].Path
						params["initialTurnsPage"] = map[string]any{"limit": 5, "itemsView": "summary"}
						result["thread"] = map[string]any{
							"id":    "thread-a2ui",
							"cwd":   f.router.cfg.Projects[0].Path,
							"turns": []any{turn},
						}
					}
					reqPayload, _ := json.Marshal(map[string]any{"id": 11, "method": method, "params": params})
					if _, err := f.policy.validateClientFrame(websocket.TextMessage, reqPayload); err != nil {
						t.Fatalf("history request rejected: %s", err.message)
					}
					respPayload, _ := json.Marshal(map[string]any{"id": 11, "result": result})
					_, hBlocks, hFinish := f.project(t, respPayload)
					if len(hBlocks) != 1 || hFinish == nil {
						t.Fatalf("expected 1 history A2UI block for %s, got %d", method, len(hBlocks))
					}
					if hBlocks[0].BlockID != b.BlockID || hBlocks[0].ArtifactID == b.ArtifactID {
						t.Fatalf("expected stable blockId and fresh artifactId: live=%+v history=%+v", b, hBlocks[0])
					}
					hFinish(true)
					if rec := f.request(t, map[string]string{"artifactId": hBlocks[0].ArtifactID}, nil); rec.Code != http.StatusOK {
						t.Fatalf("history grant read failed: status=%d", rec.Code)
					}
				})
			}
		})
	}
}

func TestA2UIArtifactCrossSessionAndCrossConnectionIsolation(t *testing.T) {
	f := newA2UIFixture(t, appServerRuntimeClaudeID, nil)
	// 同一项目内的第二个会话与独立连接，引用完全相同的 ./ui/dashboard.a2ui.jsonl。
	policyB := newAppServerGatewayPolicy(f.router, appServerRuntimeClaudeID)
	t.Cleanup(policyB.close)
	policyB.allowThread(appServerGatewayAllowedThread{
		id:        "thread-second",
		cwd:       f.workspace,
		scopeID:   "demo",
		runtimeID: appServerRuntimeClaudeID,
	})
	connB := &websocket.Conn{}
	bindingB := strings.Repeat("ef", 32)
	reqB := authedRequest(t, http.MethodGet, "/api/app-server/ws?runtime=claude", nil)
	reqB.Header.Set(htmlBindingHeader, bindingB)
	reqB.Header.Set(artifactCapabilitiesHeader, a2uiArtifactCapability)
	unbindB := f.router.bindHTMLClient(connB, reqB)
	t.Cleanup(unbindB)

	blockA := f.live(t, "见 [Panel](./ui/dashboard.a2ui.jsonl)")

	payloadB := a2uiItemCompletedNotification(
		appServerRuntimeClaudeID, "thread-second", "turn-1",
		a2uiAssistantItem(appServerRuntimeClaudeID, "见 [Panel](./ui/dashboard.a2ui.jsonl)"),
	)
	decB := policyB.observeUpstreamFrameDecision(websocket.TextMessage, payloadB)
	dataB, finishB := policyB.prepareHTMLDelivery(connB, policyB.activeSinkGen(), decB.forwardPayload, decB.artifactHistory)
	var frameB struct {
		Presentation struct {
			Blocks []htmlBlock `json:"blocks"`
		} `json:"mimiPresentation"`
	}
	if err := json.Unmarshal(dataB, &frameB); err != nil || len(frameB.Presentation.Blocks) != 1 || finishB == nil {
		t.Fatalf("expected 1 block on second session, err=%v blocks=%+v", err, frameB.Presentation.Blocks)
	}
	finishB(true)
	blockB := frameB.Presentation.Blocks[0]

	if blockA.BlockID == blockB.BlockID || blockA.ArtifactID == blockB.ArtifactID {
		t.Fatalf("distinct sessions must produce distinct blockId and artifactId: A=%+v B=%+v", blockA, blockB)
	}

	// 跨连接读取必须返回 404 且不能携带 file_not_found 提示。
	crossAB := f.request(t, map[string]string{"artifactId": blockB.ArtifactID}, nil)
	if crossAB.Code != http.StatusNotFound || crossAB.Header().Get(artifactErrorHeader) != "" {
		t.Fatalf("cross-connection read A->B must fail closed: status=%d header=%q", crossAB.Code, crossAB.Header().Get(artifactErrorHeader))
	}
	crossBA := f.request(t, map[string]string{"artifactId": blockA.ArtifactID}, func(r *http.Request) {
		r.Header.Set(htmlBindingHeader, bindingB)
	})
	if crossBA.Code != http.StatusNotFound || crossBA.Header().Get(artifactErrorHeader) != "" {
		t.Fatalf("cross-connection read B->A must fail closed: status=%d header=%q", crossBA.Code, crossBA.Header().Get(artifactErrorHeader))
	}

	// 同一连接断开只失效该连接，不影响同项目的另一个会话连接。
	f.unbind()
	if rec := f.request(t, map[string]string{"artifactId": blockA.ArtifactID}, nil); rec.Code != http.StatusNotFound {
		t.Fatalf("disconnected session A must return 404, got %d", rec.Code)
	}
	if rec := f.request(t, map[string]string{"artifactId": blockB.ArtifactID}, func(r *http.Request) {
		r.Header.Set(htmlBindingHeader, bindingB)
	}); rec.Code != http.StatusOK {
		t.Fatalf("independent session B must remain readable, got %d", rec.Code)
	}
}

func TestA2UIArtifactRejectsNonCompletedTurnsNonAssistantAndCodeExamples(t *testing.T) {
	f := newA2UIFixture(t, appServerRuntimeCodexID, nil)
	link := "见 [Panel](./ui/dashboard.a2ui.jsonl)"

	t.Run("streaming-and-non-assistant-frames", func(t *testing.T) {
		cases := []struct {
			name    string
			payload map[string]any
		}{
			{
				name: "streaming delta",
				payload: map[string]any{
					"method": "item/agentMessage/delta",
					"params": map[string]any{"threadId": "thread-a2ui", "turnId": "turn-s", "itemId": "m1", "delta": link},
				},
			},
			{
				name: "item started",
				payload: map[string]any{
					"method": "item/started",
					"params": map[string]any{"threadId": "thread-a2ui", "turnId": "turn-s", "item": a2uiAssistantItem(appServerRuntimeCodexID, link)},
				},
			},
			{
				name: "commentary phase",
				payload: map[string]any{
					"method": "item/completed",
					"params": map[string]any{
						"threadId": "thread-a2ui",
						"turnId":   "turn-c",
						"item":     map[string]any{"id": "m-c", "type": "agentMessage", "phase": "commentary", "text": link},
					},
				},
			},
			{
				name: "item status inProgress",
				payload: map[string]any{
					"method": "item/completed",
					"params": map[string]any{
						"threadId": "thread-a2ui",
						"turnId":   "turn-ip",
						"item":     map[string]any{"id": "m-ip", "type": "agentMessage", "phase": "final_answer", "status": "inProgress", "text": link},
					},
				},
			},
			{
				name: "user message",
				payload: map[string]any{
					"method": "item/completed",
					"params": map[string]any{
						"threadId": "thread-a2ui",
						"turnId":   "turn-u",
						"item":     map[string]any{"id": "u-1", "type": "userMessage", "text": link},
					},
				},
			},
			{
				name: "tool output",
				payload: map[string]any{
					"method": "item/completed",
					"params": map[string]any{
						"threadId": "thread-a2ui",
						"turnId":   "turn-tool",
						"item":     map[string]any{"id": "t-1", "type": "commandExecution", "aggregatedOutput": link, "text": link},
					},
				},
			},
			{
				name: "subagent parentItemId",
				payload: map[string]any{
					"method": "item/completed",
					"params": map[string]any{
						"threadId":     "thread-a2ui",
						"turnId":       "turn-sub",
						"parentItemId": "toolu_123",
						"item":         a2uiAssistantItem(appServerRuntimeCodexID, link),
					},
				},
			},
			{
				name: "fenced code block only",
				payload: map[string]any{
					"method": "item/completed",
					"params": map[string]any{
						"threadId": "thread-a2ui",
						"turnId":   "turn-code",
						"item":     a2uiAssistantItem(appServerRuntimeCodexID, "```md\n[Panel](./ui/dashboard.a2ui.jsonl)\n```"),
					},
				},
			},
			{
				name: "lazy blockquote continuation",
				payload: map[string]any{
					"method": "item/completed",
					"params": map[string]any{
						"threadId": "thread-a2ui",
						"turnId":   "turn-quote",
						"item":     a2uiAssistantItem(appServerRuntimeCodexID, "> Example:\n[Panel](./ui/dashboard.a2ui.jsonl)"),
					},
				},
			},
			{
				name: "inline code only",
				payload: map[string]any{
					"method": "item/completed",
					"params": map[string]any{
						"threadId": "thread-a2ui",
						"turnId":   "turn-inline",
						"item":     a2uiAssistantItem(appServerRuntimeCodexID, "示例 `./ui/dashboard.a2ui.jsonl` 与 `[Panel](./ui/dashboard.a2ui.jsonl)`"),
					},
				},
			},
		}
		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				raw, _ := json.Marshal(tc.payload)
				_, blocks, finish := f.project(t, raw)
				if len(blocks) != 0 || finish != nil {
					t.Fatalf("%s must not issue A2UI grants, got %+v", tc.name, blocks)
				}
			})
		}
	})

	t.Run("history-non-completed-turns-rejected-including-subsequent-items-list", func(t *testing.T) {
		for _, badStatus := range []string{"failed", "interrupted", "inProgress", ""} {
			turnID := "turn-" + badStatus
			if badStatus == "" {
				turnID = "turn-missing-status"
			}
			reqTurns, _ := json.Marshal(map[string]any{
				"id": 21, "method": "thread/turns/list",
				"params": map[string]any{"threadId": "thread-a2ui", "itemsView": "full"},
			})
			if _, err := f.policy.validateClientFrame(websocket.TextMessage, reqTurns); err != nil {
				t.Fatalf("turns list rejected: %s", err.message)
			}
			turnObj := map[string]any{
				"id":    turnID,
				"items": []any{a2uiAssistantItem(appServerRuntimeCodexID, link)},
			}
			if badStatus != "" {
				turnObj["status"] = badStatus
			}
			respTurns, _ := json.Marshal(map[string]any{
				"id":     21,
				"result": map[string]any{"data": []any{turnObj}, "nextCursor": nil},
			})
			_, blocks, finish := f.project(t, respTurns)
			if len(blocks) != 0 || finish != nil {
				t.Fatalf("turn status=%q must not issue grants in thread/turns/list, got %+v", badStatus, blocks)
			}
			if badStatus == "" {
				continue
			}
			// 后续按该失败/中断/进行中 turnId 调用 thread/items/list 也必须被拒绝。
			reqItems, _ := json.Marshal(map[string]any{
				"id": 22, "method": "thread/items/list",
				"params": map[string]any{"threadId": "thread-a2ui", "turnId": turnID},
			})
			if _, err := f.policy.validateClientFrame(websocket.TextMessage, reqItems); err != nil {
				t.Fatalf("items list rejected: %s", err.message)
			}
			respItems, _ := json.Marshal(map[string]any{
				"id": 22,
				"result": map[string]any{
					"data":       []any{map[string]any{"turnId": turnID, "item": a2uiAssistantItem(appServerRuntimeCodexID, link)}},
					"nextCursor": nil,
				},
			})
			_, itemBlocks, itemFinish := f.project(t, respItems)
			if len(itemBlocks) != 0 || itemFinish != nil {
				t.Fatalf("turn status=%q must not issue grants in thread/items/list, got %+v", badStatus, itemBlocks)
			}
		}
	})

	t.Run("live-failed-or-interrupted-turn-revokes-prior-item-completed-and-blocks-late-item", func(t *testing.T) {
		for _, terminal := range []string{"failed", "interrupted"} {
			turnID := "live-" + terminal
			// 模拟 Claude abort_open_items / Agy finish()->closeOpenText() 先发 item/completed 再发 turn/completed{failed|interrupted}。
			started, _ := json.Marshal(map[string]any{
				"method": "turn/started",
				"params": map[string]any{"threadId": "thread-a2ui", "turn": map[string]any{"id": turnID}},
			})
			f.project(t, started)
			_, blocks, finish := f.project(t, a2uiItemCompletedNotification(
				appServerRuntimeCodexID, "thread-a2ui", turnID, a2uiAssistantItem(appServerRuntimeCodexID, link),
			))
			if len(blocks) != 1 || finish == nil {
				t.Fatalf("expected live grant before %s", terminal)
			}
			finish(true)

			// 收到 turn/completed{failed|interrupted} 后立即吊销授权。
			doneFrame, _ := json.Marshal(map[string]any{
				"method": "turn/completed",
				"params": map[string]any{
					"threadId": "thread-a2ui",
					"turn":     map[string]any{"id": turnID, "status": terminal},
				},
			})
			f.project(t, doneFrame)

			if rec := f.request(t, map[string]string{"artifactId": blocks[0].ArtifactID}, nil); rec.Code != http.StatusNotFound {
				t.Fatalf("grant must be revoked after turn/completed{%s}, got %d", terminal, rec.Code)
			}
			// 同一失败/中断轮次随后迟到的 item/completed 也绝不能再签发。
			_, lateBlocks, lateFinish := f.project(t, a2uiItemCompletedNotification(
				appServerRuntimeCodexID, "thread-a2ui", turnID, a2uiAssistantItem(appServerRuntimeCodexID, link),
			))
			if len(lateBlocks) != 0 || lateFinish != nil {
				t.Fatalf("late item/completed after %s must not issue grants", terminal)
			}
		}
	})
}

func TestA2UIArtifactSecurityBoundariesErrorsAndLimits(t *testing.T) {
	t.Run("symlink-hardlink-directory-missing-and-128kib-limit", func(t *testing.T) {
		outside := t.TempDir()
		outsideFile := filepath.Join(outside, "secret.a2ui.jsonl")
		if err := os.WriteFile(outsideFile, []byte(`{"secret":true}`+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}

		// 恰好 128 KiB 允许通过，128 KiB + 1 字节返回 413。
		fLimit := newA2UIFixture(t, appServerRuntimeAgyID, nil)
		bLimit := fLimit.live(t, "见 [Exact](./ui/dashboard.a2ui.jsonl)")
		exact := bytes.Repeat([]byte("a"), a2uiMaxSize)
		if err := os.WriteFile(fLimit.filePath, exact, 0o600); err != nil {
			t.Fatal(err)
		}
		if rec := fLimit.request(t, map[string]string{"artifactId": bLimit.ArtifactID}, nil); rec.Code != http.StatusOK || rec.Body.Len() != a2uiMaxSize {
			t.Fatalf("exact 128 KiB file must succeed, got status=%d len=%d", rec.Code, rec.Body.Len())
		}
		if err := os.WriteFile(fLimit.filePath, append(exact, 'x'), 0o600); err != nil {
			t.Fatal(err)
		}
		if rec := fLimit.request(t, map[string]string{"artifactId": bLimit.ArtifactID}, nil); rec.Code != http.StatusRequestEntityTooLarge || rec.Body.Len() != 0 {
			t.Fatalf("128 KiB + 1 file must return 413 empty body, got status=%d len=%d", rec.Code, rec.Body.Len())
		}

		for _, kind := range []string{"file-symlink", "dir-symlink", "hardlink", "directory", "missing"} {
			t.Run(kind, func(t *testing.T) {
				f := newA2UIFixture(t, appServerRuntimeClaudeID, nil)
				b := f.live(t, "见 [Panel](./ui/dashboard.a2ui.jsonl)")
				switch kind {
				case "file-symlink":
					if err := os.Remove(f.filePath); err != nil {
						t.Fatal(err)
					}
					if err := os.Symlink(outsideFile, f.filePath); err != nil {
						t.Fatal(err)
					}
				case "dir-symlink":
					if err := os.RemoveAll(filepath.Dir(f.filePath)); err != nil {
						t.Fatal(err)
					}
					if err := os.Symlink(outside, filepath.Dir(f.filePath)); err != nil {
						t.Fatal(err)
					}
				case "hardlink":
					if err := os.Link(f.filePath, filepath.Join(f.workspace, "hardlink-copy")); err != nil {
						t.Fatal(err)
					}
				case "directory":
					if err := os.Remove(f.filePath); err != nil {
						t.Fatal(err)
					}
					if err := os.Mkdir(f.filePath, 0o700); err != nil {
						t.Fatal(err)
					}
				case "missing":
					if err := os.Remove(f.filePath); err != nil {
						t.Fatal(err)
					}
				}
				rec := f.request(t, map[string]string{"artifactId": b.ArtifactID}, nil)
				if rec.Code != http.StatusNotFound || rec.Body.Len() != 0 || rec.Header().Get("Cache-Control") != "no-store" {
					t.Fatalf("%s expected 404 empty no-store, got status=%d len=%d", kind, rec.Code, rec.Body.Len())
				}
				gotErrHeader := rec.Header().Get(artifactErrorHeader)
				if kind == "missing" && gotErrHeader != artifactErrorFileNotFound {
					t.Fatalf("missing file with valid grant must expose %s=%s, got %q", artifactErrorHeader, artifactErrorFileNotFound, gotErrHeader)
				}
				if kind != "missing" && gotErrHeader != "" {
					t.Fatalf("%s must not report file_not_found, got %q", kind, gotErrHeader)
				}
			})
		}
	})

	t.Run("error-distinctions-unauth-revoked-sinkgen-late-and-concurrent-limit", func(t *testing.T) {
		f := newA2UIFixture(t, appServerRuntimeCodexID, nil)
		b := f.live(t, "见 [Panel](./ui/dashboard.a2ui.jsonl)")

		// 未认证 -> 401。
		if rec := f.request(t, map[string]string{"artifactId": b.ArtifactID}, func(r *http.Request) {
			r.Header.Del("Authorization")
		}); rec.Code != http.StatusUnauthorized {
			t.Fatalf("unauthenticated request must return 401, got %d", rec.Code)
		}

		// 并发读取达上限：有效授权返回 429 + Retry-After: 1；无效授权返回 404。
		f.router.artifacts.mu.Lock()
		f.router.artifacts.reads = htmlMaxConcurrentReads
		f.router.artifacts.mu.Unlock()
		busy := f.request(t, map[string]string{"artifactId": b.ArtifactID}, nil)
		if busy.Code != http.StatusTooManyRequests || busy.Header().Get("Retry-After") != "1" {
			t.Fatalf("expected 429 Retry-After: 1 for valid busy grant, got status=%d retry=%q", busy.Code, busy.Header().Get("Retry-After"))
		}
		if unknownBusy := f.request(t, map[string]string{"artifactId": strings.Repeat("0", 32)}, nil); unknownBusy.Code != http.StatusNotFound {
			t.Fatalf("unknown grant under busy load must return 404, got %d", unknownBusy.Code)
		}
		f.router.artifacts.mu.Lock()
		f.router.artifacts.reads = 0
		f.router.artifacts.mu.Unlock()

		// sinkGen 切换 -> 原授权失效（404），旧 sinkGen 的迟到历史响应不能签发。
		f.policy.currentSinkGen = func() uint64 { return 2 }
		if rec := f.request(t, map[string]string{"artifactId": b.ArtifactID}, nil); rec.Code != http.StatusNotFound {
			t.Fatalf("sinkGen switch must invalidate grant, got %d", rec.Code)
		}
		staleHistory := &appServerGatewayPendingHistoryRequest{
			method: "thread/turns/list", threadID: "thread-a2ui", artifactSinkGen: 1,
		}
		stalePayload, _ := json.Marshal(map[string]any{
			"id": 99,
			"result": map[string]any{
				"data": []any{map[string]any{
					"id": "turn-stale", "status": "completed",
					"items": []any{a2uiAssistantItem(appServerRuntimeCodexID, "见 [Panel](./ui/dashboard.a2ui.jsonl)")},
				}},
			},
		})
		if _, finish := f.policy.prepareHTMLDelivery(f.conn, 2, stalePayload, staleHistory); finish != nil {
			t.Fatal("stale history sinkGen must not issue A2UI grant")
		}

		// 恢复当前 sinkGen 重新签发，然后撤回线程授权 -> 立即返回 404。
		b2 := f.live(t, "见 [Panel](./ui/dashboard.a2ui.jsonl)")
		f.policy.mu.Lock()
		delete(f.policy.allowedThreads, "thread-a2ui")
		f.policy.mu.Unlock()
		f.router.gatewayThreadsMu.Lock()
		delete(f.router.gatewayThreads, gatewayThreadCacheKey(appServerRuntimeCodexID, "thread-a2ui"))
		f.router.gatewayThreadsMu.Unlock()
		if rec := f.request(t, map[string]string{"artifactId": b2.ArtifactID}, nil); rec.Code != http.StatusNotFound {
			t.Fatalf("revoked thread must return 404, got %d", rec.Code)
		}

		// 重新允许线程并签发，然后撤回项目作用域（空项目注册表）-> 立即返回 404。
		f.policy.allowThread(appServerGatewayAllowedThread{
			id: "thread-a2ui", cwd: f.workspace, scopeID: "demo", runtimeID: appServerRuntimeCodexID,
		})
		b3 := f.live(t, "见 [Panel](./ui/dashboard.a2ui.jsonl)")
		emptyProjects, err := projects.NewRegistry(nil)
		if err != nil {
			t.Fatal(err)
		}
		f.router.projects = emptyProjects
		if rec := f.request(t, map[string]string{"artifactId": b3.ArtifactID}, nil); rec.Code != http.StatusNotFound {
			t.Fatalf("revoked project scope must return 404, got %d", rec.Code)
		}

		// 未登记/迟到的上游历史响应被网关丢弃，不产生任何授权。
		unroutable, _ := json.Marshal(map[string]any{
			"id": 777,
			"result": map[string]any{
				"data": []any{map[string]any{
					"id": "turn-late", "status": "completed",
					"items": []any{a2uiAssistantItem(appServerRuntimeCodexID, "见 [Panel](./ui/dashboard.a2ui.jsonl)")},
				}},
			},
		})
		if decision := f.policy.observeUpstreamFrameDecision(websocket.TextMessage, unroutable); decision.forward {
			t.Fatal("unroutable/late history response must be dropped")
		}
	})
}

func TestA2UIArtifactLegacyNegotiationAndIndependentCapabilityDisable(t *testing.T) {
	t.Run("legacy-unbound-and-html-only-clients-get-no-a2ui-blocks", func(t *testing.T) {
		f := newA2UIFixture(t, appServerRuntimeCodexID, nil)
		prose := "见 [Panel](./ui/dashboard.a2ui.jsonl)"
		notif := a2uiItemCompletedNotification(appServerRuntimeCodexID, "thread-a2ui", "turn-1", a2uiAssistantItem(appServerRuntimeCodexID, prose))

		// 1) 完全未绑定旧客户端：原帧原样透传。
		if data, done := f.policy.prepareHTMLDelivery(&websocket.Conn{}, 0, notif, nil); !bytes.Equal(data, notif) || done != nil {
			t.Fatal("unbound legacy client must receive untouched frame")
		}

		// 2) 已发布 HTML-only 客户端（仅带 X-Mimi-Artifact-Binding，不带 X-Mimi-Artifact-Capabilities）：
		//    只接收 Codex HTML block，绝不接收 A2UI block。
		legacyConn := &websocket.Conn{}
		legacyReq := authedRequest(t, http.MethodGet, "/api/app-server/ws", nil)
		legacyReq.Header.Set(htmlBindingHeader, strings.Repeat("11", 32))
		unbindLegacy := f.router.bindHTMLClient(legacyConn, legacyReq)
		defer unbindLegacy()

		if data, done := f.policy.prepareHTMLDelivery(legacyConn, 0, notif, nil); !bytes.Equal(data, notif) || done != nil {
			t.Fatal("HTML-only client without a2ui_artifact_v1 must receive no A2UI blocks")
		}

		// 3) 仅声明 interactive_artifact_v1 的客户端同样不接收 A2UI block。
		htmlOnlyConn := &websocket.Conn{}
		htmlOnlyReq := authedRequest(t, http.MethodGet, "/api/app-server/ws", nil)
		htmlOnlyReq.Header.Set(htmlBindingHeader, strings.Repeat("22", 32))
		htmlOnlyReq.Header.Set(artifactCapabilitiesHeader, htmlArtifactCapability)
		unbindHTMLOnly := f.router.bindHTMLClient(htmlOnlyConn, htmlOnlyReq)
		defer unbindHTMLOnly()

		if data, done := f.policy.prepareHTMLDelivery(htmlOnlyConn, 0, notif, nil); !bytes.Equal(data, notif) || done != nil {
			t.Fatal("client declaring only interactive_artifact_v1 must receive no A2UI blocks")
		}
	})

	t.Run("disable-a2ui-independently-from-html", func(t *testing.T) {
		f := newA2UIFixture(t, appServerRuntimeCodexID, func(cfg *config.Config) {
			cfg.Capabilities.Disabled = []string{a2uiArtifactCapability}
		})
		if f.router.capabilities.enabled(a2uiArtifactCapability) || !f.router.capabilities.enabled(htmlArtifactCapability) {
			t.Fatal("expected only a2ui_artifact_v1 disabled while interactive_artifact_v1 remains enabled")
		}
		if status := f.router.capabilities.status(a2uiArtifactCapability); status.State != capabilityStateLocallyDisabled ||
			status.Reason != capabilityReasonDisabledByLocalConfig {
			t.Fatalf("unexpected disabled status: %+v", status)
		}
		notif := a2uiItemCompletedNotification(appServerRuntimeCodexID, "thread-a2ui", "turn-1",
			a2uiAssistantItem(appServerRuntimeCodexID, "见 [Panel](./ui/dashboard.a2ui.jsonl)"))
		_, blocks, finish := f.project(t, notif)
		if len(blocks) != 0 || finish != nil {
			t.Fatalf("locally disabled a2ui_artifact_v1 must not issue blocks, got %+v", blocks)
		}
	})

	t.Run("disable-html-keeps-a2ui-working-and-disable-both-returns-503", func(t *testing.T) {
		f := newA2UIFixture(t, appServerRuntimeClaudeID, func(cfg *config.Config) {
			cfg.Capabilities.Disabled = []string{htmlArtifactCapability}
		})
		if f.router.capabilities.enabled(htmlArtifactCapability) || !f.router.capabilities.enabled(a2uiArtifactCapability) {
			t.Fatal("expected a2ui_artifact_v1 enabled while interactive_artifact_v1 disabled")
		}
		b := f.live(t, "见 [Panel](./ui/dashboard.a2ui.jsonl)")
		if rec := f.request(t, map[string]string{"artifactId": b.ArtifactID}, nil); rec.Code != http.StatusOK {
			t.Fatalf("expected A2UI read 200 when only HTML disabled, got %d", rec.Code)
		}

		// 同时关闭两者（或在仅 Claude 主机上关闭 a2ui_artifact_v1）时，/api/artifacts/read 返回 503。
		sDisabled := newTestServerWithConfig(t, func(cfg *config.Config) {
			cfg.AppServer.Transport = "ssh"
			cfg.Claude.Enabled = true
			cfg.Capabilities.Disabled = []string{a2uiArtifactCapability}
		})
		req := authedRequest(t, http.MethodPost, "/api/artifacts/read", map[string]string{"artifactId": strings.Repeat("a", 32)})
		req.Header.Set(protocolcontract.ClientRevisionHeader, "2")
		req.Header.Set(protocolcontract.MinimumServerRevisionHeader, "1")
		rec := httptest.NewRecorder()
		sDisabled.handler.ServeHTTP(rec, req)
		if rec.Code != http.StatusServiceUnavailable {
			t.Fatalf("expected 503 when all artifact capabilities disabled/unavailable, got %d body=%s", rec.Code, rec.Body.String())
		}
		var errBody map[string]string
		if json.Unmarshal(rec.Body.Bytes(), &errBody) != nil ||
			errBody["code"] != "capability_locally_disabled" || errBody["capability"] != a2uiArtifactCapability {
			t.Fatalf("unexpected 503 capability payload: %s", rec.Body.String())
		}
	})

	t.Run("ssh-codex-cannot-issue-a2ui-even-when-claude-is-enabled", func(t *testing.T) {
		f := newA2UIFixture(t, appServerRuntimeCodexID, func(cfg *config.Config) {
			cfg.AppServer.Transport = "ssh"
			cfg.Claude.Enabled = true
		})
		if !f.router.capabilities.enabled(a2uiArtifactCapability) {
			t.Fatal("host capability should remain enabled for local Claude")
		}
		notif := a2uiItemCompletedNotification(appServerRuntimeCodexID, "thread-a2ui", "turn-1",
			a2uiAssistantItem(appServerRuntimeCodexID, "见 [Panel](./ui/dashboard.a2ui.jsonl)"))
		_, blocks, finish := f.project(t, notif)
		if len(blocks) != 0 || finish != nil {
			t.Fatalf("remote SSH Codex session must not issue local A2UI grants, got %+v", blocks)
		}
	})
}

func TestA2UIArtifactEndToEndBridgeAndCodexDelivery(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("verified workspace artifact reads require O_NOFOLLOW file handles")
	}

	// 验证 Claude / Antigravity 共用的 copyClaudeBridgeFrames -> forwardClaudeBridgeFrameWithContext
	// 在真实 WebSocket 连接上完成 A2UI 投递、提交与 POST /api/artifacts/read 闭环。
	for _, runtimeID := range []string{appServerRuntimeClaudeID, appServerRuntimeAgyID} {
		t.Run(runtimeID, func(t *testing.T) {
			s := newTestServerWithConfig(t, func(cfg *config.Config) {
				cfg.AppServer.Transport = "local"
				cfg.Claude.Enabled = true
				cfg.Agy.Enabled = true
			})
			root, err := filepath.EvalSymlinks(s.router.cfg.Projects[0].Path)
			if err != nil {
				t.Fatal(err)
			}
			artifactPath := filepath.Join(root, "panel.a2ui.jsonl")
			wantContent := `{"surfaceUpdate":{"surfaceId":"e2e-` + runtimeID + `"}}` + "\n"
			if err := os.WriteFile(artifactPath, []byte(wantContent), 0o600); err != nil {
				t.Fatal(err)
			}

			binding := strings.Repeat("7a", 32)
			policy := newAppServerGatewayPolicy(s.router, runtimeID)
			defer policy.close()
			policy.allowThread(appServerGatewayAllowedThread{
				id:        "thr-e2e",
				cwd:       root,
				scopeID:   "demo",
				runtimeID: runtimeID,
			})

			upstreamLine := a2uiItemCompletedNotification(
				runtimeID, "thr-e2e", "turn-e2e",
				a2uiAssistantItem(runtimeID, "打开 [面板](./panel.a2ui.jsonl)"),
			)
			doneCh := make(chan struct{})
			wsSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				conn, err := s.router.upgrader.Upgrade(w, r, nil)
				if err != nil {
					return
				}
				defer conn.Close()
				defer s.router.bindHTMLClient(conn, r)()
				var writeMu sync.Mutex
				_ = copyClaudeBridgeFrames(
					r.Context(),
					bufio.NewReader(bytes.NewReader(append(upstreamLine, '\n'))),
					conn,
					&writeMu,
					policy,
					nil,
					nil,
					"",
					0,
					nil,
				)
				<-doneCh
			}))
			defer wsSrv.Close()
			defer close(doneCh)

			head := authedRequest(t, http.MethodGet, appServerGatewayPath, nil).Header
			head.Set(htmlBindingHeader, binding)
			head.Set(artifactCapabilitiesHeader, a2uiArtifactCapability)
			clientConn, _, err := websocket.DefaultDialer.Dial(wsURL(wsSrv.URL, "/"), head)
			if err != nil {
				t.Fatalf("dial bridge ws: %v", err)
			}
			defer clientConn.Close()
			_ = clientConn.SetReadDeadline(time.Now().Add(3 * time.Second))

			var frame struct {
				Presentation struct {
					Blocks []htmlBlock `json:"blocks"`
				} `json:"mimiPresentation"`
			}
			if err := clientConn.ReadJSON(&frame); err != nil || len(frame.Presentation.Blocks) != 1 {
				t.Fatalf("expected 1 delivered A2UI block over %s ws: err=%v blocks=%+v", runtimeID, err, frame.Presentation.Blocks)
			}
			block := frame.Presentation.Blocks[0]
			if block.Kind != a2uiArtifactKind || block.RelativePath != "panel.a2ui.jsonl" {
				t.Fatalf("unexpected block: %+v", block)
			}

			readReq := authedRequest(t, http.MethodPost, "/api/artifacts/read", map[string]string{
				"artifactId": block.ArtifactID,
			})
			readReq.Header.Set(htmlBindingHeader, binding)
			readReq.Header.Set(protocolcontract.ClientRevisionHeader, "2")
			readReq.Header.Set(protocolcontract.MinimumServerRevisionHeader, "1")
			rec := httptest.NewRecorder()
			s.handler.ServeHTTP(rec, readReq)
			if rec.Code != http.StatusOK || rec.Body.String() != wantContent {
				t.Fatalf("e2e %s read failed: status=%d body=%q", runtimeID, rec.Code, rec.Body.String())
			}
		})
	}
}

func TestA2UIAndHTMLCoexistInSingleCodexMessage(t *testing.T) {
	f := newA2UIFixture(t, appServerRuntimeCodexID, nil)
	home, ok := htmlLocalHome(f.router.cfg)
	if !ok {
		t.Fatal("expected local codex home")
	}
	vizPath := filepath.Join(home, "visualizations", "2026", "12", "23", "thread-a2ui", "chart.html")
	if err := os.MkdirAll(filepath.Dir(vizPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(vizPath, []byte("<p>chart</p>"), 0o600); err != nil {
		t.Fatal(err)
	}
	text := fmt.Sprintf("图：\n%s\n交互：[面板](./ui/dashboard.a2ui.jsonl)", htmlMarker(vizPath))
	_, blocks, finish := f.project(t, a2uiItemCompletedNotification(
		appServerRuntimeCodexID, "thread-a2ui", "turn-both", a2uiAssistantItem(appServerRuntimeCodexID, text),
	))
	if len(blocks) != 2 || finish == nil {
		t.Fatalf("expected 2 coexisting blocks (html + a2ui), got %+v", blocks)
	}
	finish(true)
	if blocks[0].Kind != htmlArtifactKind || blocks[0].RelativePath != "" ||
		blocks[1].Kind != a2uiArtifactKind || blocks[1].RelativePath != "ui/dashboard.a2ui.jsonl" {
		t.Fatalf("unexpected mixed blocks: %+v", blocks)
	}
	if rec := f.request(t, map[string]string{"artifactId": blocks[0].ArtifactID}, nil); rec.Code != http.StatusOK || rec.Body.String() != "<p>chart</p>" {
		t.Fatalf("HTML read failed: status=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec := f.request(t, map[string]string{"artifactId": blocks[1].ArtifactID}, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"surfaceId":"s1"`) {
		t.Fatalf("A2UI read failed: status=%d body=%q", rec.Code, rec.Body.String())
	}
}

func TestA2UIArtifactErrorNotificationRevocationCrossProjectAndForgedPresentation(t *testing.T) {
	otherProjectDir := t.TempDir()
	otherFile := filepath.Join(otherProjectDir, "other.a2ui.jsonl")
	if err := os.WriteFile(otherFile, []byte(`{"surfaceUpdate":{"surfaceId":"other"}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	f := newA2UIFixture(t, appServerRuntimeCodexID, func(cfg *config.Config) {
		cfg.Projects = append(cfg.Projects, config.ProjectConfig{
			ID:   "other",
			Name: "Other",
			Path: otherProjectDir,
		})
	})

	// 1) 引用另一个已登记项目的 .a2ui.jsonl 绝不能在当前会话获得授权。
	otherReal, err := filepath.EvalSymlinks(otherProjectDir)
	if err != nil {
		t.Fatal(err)
	}
	crossProjText := fmt.Sprintf("见 [Other](%s)", filepath.Join(otherReal, "other.a2ui.jsonl"))
	_, crossBlocks, crossFinish := f.project(t, a2uiItemCompletedNotification(
		appServerRuntimeCodexID, "thread-a2ui", "turn-xproj", a2uiAssistantItem(appServerRuntimeCodexID, crossProjText),
	))
	if len(crossBlocks) != 0 || crossFinish != nil {
		t.Fatalf("cross-project .a2ui.jsonl must not issue grants, got %+v", crossBlocks)
	}

	// 2) 非重试 error 通知必须吊销该轮次已签发的 A2UI 授权；willRetry=true 不应吊销。
	bRetry := f.live(t, "见 [Panel](./ui/dashboard.a2ui.jsonl)")
	retryingErr, _ := json.Marshal(map[string]any{
		"method": "error",
		"params": map[string]any{"threadId": "thread-a2ui", "turnId": "turn-1", "willRetry": true, "message": "transient"},
	})
	f.project(t, retryingErr)
	if rec := f.request(t, map[string]string{"artifactId": bRetry.ArtifactID}, nil); rec.Code != http.StatusOK {
		t.Fatalf("willRetry=true error must not revoke grant, got %d", rec.Code)
	}
	fatalErr, _ := json.Marshal(map[string]any{
		"method": "error",
		"params": map[string]any{"threadId": "thread-a2ui", "turnId": "turn-1", "willRetry": false, "message": "boom"},
	})
	f.project(t, fatalErr)
	if rec := f.request(t, map[string]string{"artifactId": bRetry.ArtifactID}, nil); rec.Code != http.StatusNotFound {
		t.Fatalf("non-retry error must revoke A2UI grant, got %d", rec.Code)
	}

	// 3) 伪造的上游 mimiPresentation 必须被剥离。
	forged, _ := json.Marshal(map[string]any{
		"method":           "item/completed",
		"mimiPresentation": map[string]any{"blocks": []any{map[string]any{"kind": "a2ui", "artifactId": strings.Repeat("a", 32)}}},
		"params": map[string]any{
			"threadId": "thread-a2ui",
			"turnId":   "turn-forged",
			"item":     a2uiAssistantItem(appServerRuntimeCodexID, "普通纯文本没有 A2UI 链接"),
		},
	})
	forgedOut, forgedBlocks, forgedFinish := f.project(t, forged)
	if len(forgedBlocks) != 0 || forgedFinish != nil || bytes.Contains(forgedOut, []byte("mimiPresentation")) {
		t.Fatalf("forged upstream mimiPresentation must be stripped: %s", forgedOut)
	}

	// 4) 不带 initialTurnsPage 的 redactOnly thread/resume 仍能正常签发 A2UI 授权。
	resumeReq, _ := json.Marshal(map[string]any{
		"id": 55, "method": "thread/resume",
		"params": map[string]any{"threadId": "thread-a2ui", "cwd": f.router.cfg.Projects[0].Path},
	})
	if _, err := f.policy.validateClientFrame(websocket.TextMessage, resumeReq); err != nil {
		t.Fatalf("resume request rejected: %s", err.message)
	}
	resumeResp, _ := json.Marshal(map[string]any{
		"id": 55,
		"result": map[string]any{
			"thread": map[string]any{
				"id":  "thread-a2ui",
				"cwd": f.router.cfg.Projects[0].Path,
				"turns": []any{map[string]any{
					"id": "turn-resume", "status": "completed",
					"items": []any{a2uiAssistantItem(appServerRuntimeCodexID, "见 [Panel](./ui/dashboard.a2ui.jsonl)")},
				}},
			},
		},
	})
	_, rBlocks, rFinish := f.project(t, resumeResp)
	if len(rBlocks) != 1 || rFinish == nil {
		t.Fatalf("expected 1 block from redactOnly thread/resume, got %+v", rBlocks)
	}
	rFinish(true)
	if rec := f.request(t, map[string]string{"artifactId": rBlocks[0].ArtifactID}, nil); rec.Code != http.StatusOK {
		t.Fatalf("redactOnly thread/resume A2UI read failed: status=%d", rec.Code)
	}

	// 5) session_file_references.go 绝不能把 .a2ui.jsonl 纳入 /tmp 普通文件授权。
	var tmpPaths []string
	collectAgentItemFilePaths("agentMessage", map[string]any{
		"text": "见 /tmp/card.a2ui.jsonl 和 [Notes](/tmp/notes.txt)",
	}, func(path string) {
		tmpPaths = append(tmpPaths, path)
	})
	if len(tmpPaths) != 1 || tmpPaths[0] != "/tmp/notes.txt" {
		t.Fatalf(".a2ui.jsonl must never enter ordinary temporary file grants: %v", tmpPaths)
	}
}

func TestA2UIArtifactCodexWebSocketEndToEndReconnect(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("verified workspace artifact reads require O_NOFOLLOW file handles")
	}
	for _, broker := range []bool{false, true} {
		name := "direct"
		if broker {
			name = "broker"
		}
		t.Run(name, func(t *testing.T) {
			f := newA2UIFixture(t, appServerRuntimeCodexID, nil)
			f.unbind()
			var sentLive atomic.Bool
			upstreamURL, _, _ := fakeAppServerUpstream(t, func(upstream *websocket.Conn, kind int, payload []byte) {
				var request struct {
					Method string `json:"method"`
					ID     any    `json:"id"`
				}
				if json.Unmarshal(payload, &request) != nil {
					return
				}
				switch request.Method {
				case "initialize":
					_ = upstream.WriteJSON(map[string]any{"id": request.ID, "result": map[string]any{"userAgent": "fixture"}})
				case "initialized":
					if sentLive.CompareAndSwap(false, true) {
						_ = upstream.WriteMessage(kind, a2uiItemCompletedNotification(
							appServerRuntimeCodexID, "thread-a2ui", "turn-e2e",
							a2uiAssistantItem(appServerRuntimeCodexID, "请看 [面板](./ui/dashboard.a2ui.jsonl)"),
						))
						_ = upstream.WriteJSON(map[string]any{
							"method": "turn/completed",
							"params": map[string]any{
								"threadId": "thread-a2ui",
								"turn":     map[string]any{"id": "turn-e2e", "status": "completed"},
							},
						})
					}
				case "thread/turns/list":
					_ = upstream.WriteJSON(map[string]any{
						"id": request.ID,
						"result": map[string]any{
							"data": []any{map[string]any{
								"id":     "turn-e2e",
								"status": "completed",
								"items":  []any{},
							}},
							"nextCursor": nil,
						},
					})
				case "thread/items/list":
					_ = upstream.WriteJSON(map[string]any{
						"id": request.ID,
						"result": map[string]any{
							"data": []any{map[string]any{
								"turnId": "turn-e2e",
								"item":   a2uiAssistantItem(appServerRuntimeCodexID, "请看 [面板](./ui/dashboard.a2ui.jsonl)"),
							}},
							"nextCursor": nil,
						},
					})
				}
			})
			f.router.appServerSSH = directWSTestTransport{upstreamURL: upstreamURL}
			f.router.cfg.AppServer.ApprovalBroker = &broker
			srv := httptest.NewServer(f.handler)
			defer srv.Close()
			defer f.router.shutdownCodexGateways()

			connect := func(binding string) *websocket.Conn {
				head := authedRequest(t, http.MethodGet, appServerGatewayPath, nil).Header
				head.Set(htmlBindingHeader, binding)
				head.Set(artifactCapabilitiesHeader, htmlArtifactCapability+","+a2uiArtifactCapability)
				conn, _, err := websocket.DefaultDialer.Dial(wsURL(srv.URL, appServerGatewayPath)+"?session=a2ui-e2e", head)
				if err != nil {
					t.Fatalf("dial codex ws: %v", err)
				}
				_ = conn.SetReadDeadline(time.Now().Add(4 * time.Second))
				if err := conn.WriteJSON(map[string]any{
					"id": 1, "method": "initialize",
					"params": map[string]any{"clientInfo": map[string]any{"name": "mimi_remote", "version": "0.1.0"}},
				}); err != nil {
					t.Fatalf("initialize write: %v", err)
				}
				var resp map[string]any
				if err := conn.ReadJSON(&resp); err != nil || resp["result"] == nil {
					t.Fatalf("initialize read: %v", err)
				}
				if err := conn.WriteJSON(map[string]any{"method": "initialized", "params": map[string]any{}}); err != nil {
					t.Fatalf("initialized write: %v", err)
				}
				return conn
			}
			readBlock := func(conn *websocket.Conn) htmlBlock {
				var frame struct {
					Presentation struct {
						Blocks []htmlBlock `json:"blocks"`
					} `json:"mimiPresentation"`
				}
				if err := conn.ReadJSON(&frame); err != nil || len(frame.Presentation.Blocks) != 1 {
					t.Fatalf("expected 1 A2UI block: err=%v blocks=%+v", err, frame.Presentation.Blocks)
				}
				return frame.Presentation.Blocks[0]
			}

			conn := connect(f.binding)
			live := readBlock(conn)
			// 读掉随后到达的 turn/completed{completed} 通知。
			var turnDone map[string]any
			if err := conn.ReadJSON(&turnDone); err != nil || turnDone["method"] != "turn/completed" {
				t.Fatalf("expected turn/completed notification after item/completed: err=%v frame=%v", err, turnDone)
			}
			if live.Kind != a2uiArtifactKind || live.RelativePath != "ui/dashboard.a2ui.jsonl" {
				t.Fatalf("unexpected live A2UI block: %+v", live)
			}
			if rec := f.request(t, map[string]string{"artifactId": live.ArtifactID}, nil); rec.Code != http.StatusOK {
				t.Fatalf("live A2UI read failed: %d", rec.Code)
			}
			if broker {
				_ = conn.Close()
				nextBinding := strings.Repeat("bc", 32)
				conn = connect(nextBinding)
				// 旧绑定和新绑定都无法读取断连前的旧 artifactId。
				if rec := f.request(t, map[string]string{"artifactId": live.ArtifactID}, nil); rec.Code != http.StatusNotFound {
					t.Fatalf("old binding must fail after disconnect: %d", rec.Code)
				}
				f.binding = nextBinding
				if rec := f.request(t, map[string]string{"artifactId": live.ArtifactID}, nil); rec.Code != http.StatusNotFound {
					t.Fatalf("new binding must not read old artifactId: %d", rec.Code)
				}
			}
			defer conn.Close()

			// 重连后按真实流程先拉 thread/turns/list 确认轮次已完成，再拉 thread/items/list 刷新短期引用。
			if err := conn.WriteJSON(map[string]any{
				"id": 10, "method": "thread/turns/list",
				"params": map[string]any{"threadId": "thread-a2ui", "limit": 5, "itemsView": "summary"},
			}); err != nil {
				t.Fatalf("turns list request write: %v", err)
			}
			var turnsResp map[string]any
			if err := conn.ReadJSON(&turnsResp); err != nil || turnsResp["result"] == nil {
				t.Fatalf("turns list response read: %v %v", err, turnsResp)
			}
			if err := conn.WriteJSON(map[string]any{
				"id": 2, "method": "thread/items/list",
				"params": map[string]any{"threadId": "thread-a2ui", "turnId": "turn-e2e", "limit": 250, "sortDirection": "desc"},
			}); err != nil {
				t.Fatalf("history request write: %v", err)
			}
			historyBlock := readBlock(conn)
			if historyBlock.BlockID != live.BlockID || historyBlock.ArtifactID == live.ArtifactID {
				t.Fatalf("expected same blockId and fresh artifactId: live=%+v history=%+v", live, historyBlock)
			}
			if rec := f.request(t, map[string]string{"artifactId": historyBlock.ArtifactID}, nil); rec.Code != http.StatusOK {
				t.Fatalf("history A2UI read failed: %d", rec.Code)
			}
		})
	}
}

func TestA2UIArtifactSubdirectoryAndSymlinkProjectWorkspaceAnchoring(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("verified workspace artifact reads require O_NOFOLLOW file handles")
	}

	t.Run("sibling-subdirectory-must-not-misanchor-via-project-root", func(t *testing.T) {
		baseDir, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		repoRoot := filepath.Join(baseDir, "repo")
		subA := filepath.Join(repoRoot, "sub-a")
		subB := filepath.Join(repoRoot, "sub-b")
		for _, dir := range []string{subA, subB} {
			if err := os.MkdirAll(dir, 0o700); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.WriteFile(filepath.Join(subA, "a.a2ui.jsonl"), []byte(`{"surfaceUpdate":{"surfaceId":"a"}}`+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(subB, "b.a2ui.jsonl"), []byte(`{"surfaceUpdate":{"surfaceId":"b"}}`+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		// 即使 sub-a/sub-b/b.a2ui.jsonl 碰巧存在，引用 /repo/sub-b/b.a2ui.jsonl 也绝不能被改锚到 sub-a 内。
		if err := os.MkdirAll(filepath.Join(subA, "sub-b"), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(subA, "sub-b", "b.a2ui.jsonl"), []byte(`{"surfaceUpdate":{"surfaceId":"wrong"}}`+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}

		f := newA2UIFixture(t, appServerRuntimeClaudeID, func(cfg *config.Config) {
			cfg.Projects = []config.ProjectConfig{{ID: "repo", Name: "Repo", Path: repoRoot}}
		})
		f.policy.allowThread(appServerGatewayAllowedThread{
			id: "thread-sub-a", cwd: subA, scopeID: "repo", runtimeID: appServerRuntimeClaudeID,
		})

		// 兄弟子目录引用必须被拒绝。
		siblingText := fmt.Sprintf("见 [Sibling](%s)", filepath.Join(subB, "b.a2ui.jsonl"))
		_, siblingBlocks, siblingFinish := f.project(t, a2uiItemCompletedNotification(
			appServerRuntimeClaudeID, "thread-sub-a", "turn-sib", a2uiAssistantItem(appServerRuntimeClaudeID, siblingText),
		))
		if len(siblingBlocks) != 0 || siblingFinish != nil {
			t.Fatalf("sibling subdirectory reference must be rejected, got %+v", siblingBlocks)
		}

		// 当前子目录内引用正常授权并读取。
		ownText := fmt.Sprintf("见 [Own](%s)", filepath.Join(subA, "a.a2ui.jsonl"))
		_, ownBlocks, ownFinish := f.project(t, a2uiItemCompletedNotification(
			appServerRuntimeClaudeID, "thread-sub-a", "turn-own", a2uiAssistantItem(appServerRuntimeClaudeID, ownText),
		))
		if len(ownBlocks) != 1 || ownFinish == nil || ownBlocks[0].RelativePath != "a.a2ui.jsonl" {
			t.Fatalf("expected own subdirectory block, got %+v", ownBlocks)
		}
		ownFinish(true)
		if rec := f.request(t, map[string]string{"artifactId": ownBlocks[0].ArtifactID}, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"surfaceId":"a"`) {
			t.Fatalf("own subdirectory read failed: status=%d body=%q", rec.Code, rec.Body.String())
		}
	})

	t.Run("symlinked-project-subdirectory-alias-resolves-without-doubling-and-rejects-sibling", func(t *testing.T) {
		baseDir, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		realRepo := filepath.Join(baseDir, "real-repo")
		linkRepo := filepath.Join(baseDir, "link-repo")
		subA := filepath.Join(realRepo, "sub-a")
		subB := filepath.Join(realRepo, "sub-b")
		for _, dir := range []string{subA, subB} {
			if err := os.MkdirAll(dir, 0o700); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.Symlink(realRepo, linkRepo); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(subA, "ui.a2ui.jsonl"), []byte(`{"surfaceUpdate":{"surfaceId":"sym-sub-a"}}`+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(subB, "ui.a2ui.jsonl"), []byte(`{"surfaceUpdate":{"surfaceId":"sym-sub-b"}}`+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}

		f := newA2UIFixture(t, appServerRuntimeAgyID, func(cfg *config.Config) {
			cfg.Projects = []config.ProjectConfig{{ID: "sym", Name: "Sym", Path: linkRepo}}
		})
		f.policy.allowThread(appServerGatewayAllowedThread{
			id: "thread-sym-a", cwd: subA, scopeID: "sym", runtimeID: appServerRuntimeAgyID,
		})

		// 通过符号链接项目别名引用同一子目录，不能出现 sub-a/sub-a 双重拼接。
		aliasPath := filepath.Join(linkRepo, "sub-a", "ui.a2ui.jsonl")
		_, blocks, finish := f.project(t, a2uiItemCompletedNotification(
			appServerRuntimeAgyID, "thread-sym-a", "turn-sym", a2uiAssistantItem(appServerRuntimeAgyID, "见 [Sym]("+aliasPath+")"),
		))
		if len(blocks) != 1 || finish == nil || blocks[0].RelativePath != "ui.a2ui.jsonl" {
			t.Fatalf("expected clean relativePath ui.a2ui.jsonl for symlinked subdir alias, got %+v", blocks)
		}
		finish(true)
		if rec := f.request(t, map[string]string{"artifactId": blocks[0].ArtifactID}, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"surfaceId":"sym-sub-a"`) {
			t.Fatalf("symlinked subdir alias read failed: status=%d body=%q", rec.Code, rec.Body.String())
		}

		// 通过符号链接项目别名引用兄弟子目录必须被拒绝。
		siblingAliasPath := filepath.Join(linkRepo, "sub-b", "ui.a2ui.jsonl")
		_, sibBlocks, sibFinish := f.project(t, a2uiItemCompletedNotification(
			appServerRuntimeAgyID, "thread-sym-a", "turn-sym-sib", a2uiAssistantItem(appServerRuntimeAgyID, "见 [Sib]("+siblingAliasPath+")"),
		))
		if len(sibBlocks) != 0 || sibFinish != nil {
			t.Fatalf("sibling via symlinked project alias must be rejected, got %+v", sibBlocks)
		}
	})
}

func TestA2UIArtifactItemsListFailClosedForUnseenAndEvictedTurns(t *testing.T) {
	f := newA2UIFixture(t, appServerRuntimeClaudeID, nil)
	link := "见 [Panel](./ui/dashboard.a2ui.jsonl)"

	queryItems := func(t *testing.T, id int, turnID string, extraEntry map[string]any) ([]htmlBlock, func(bool)) {
		t.Helper()
		reqPayload, _ := json.Marshal(map[string]any{
			"id": id, "method": "thread/items/list",
			"params": map[string]any{"threadId": "thread-a2ui", "turnId": turnID},
		})
		if _, err := f.policy.validateClientFrame(websocket.TextMessage, reqPayload); err != nil {
			t.Fatalf("items list request rejected: %s", err.message)
		}
		entry := map[string]any{
			"turnId": turnID,
			"item":   a2uiAssistantItem(appServerRuntimeClaudeID, link),
		}
		for k, v := range extraEntry {
			entry[k] = v
		}
		respPayload, _ := json.Marshal(map[string]any{
			"id":     id,
			"result": map[string]any{"data": []any{entry}, "nextCursor": nil},
		})
		_, blocks, finish := f.project(t, respPayload)
		return blocks, finish
	}

	// 1) 未观测过状态的 turn 直接请求 thread/items/list（无 turnStatus）必须 fail-closed。
	if blocks, finish := queryItems(t, 101, "turn-unseen", nil); len(blocks) != 0 || finish != nil {
		t.Fatalf("unseen turn in thread/items/list must fail closed, got %+v", blocks)
	}

	// 2) entry 显式携带 turnStatus="completed" 时允许签发；携带非 completed 状态时拒绝。
	if blocks, finish := queryItems(t, 102, "turn-explicit-failed", map[string]any{"turnStatus": "failed"}); len(blocks) != 0 || finish != nil {
		t.Fatalf("explicit failed turnStatus must be rejected, got %+v", blocks)
	}
	explicitBlocks, explicitFinish := queryItems(t, 103, "turn-explicit-ok", map[string]any{"turnStatus": "completed"})
	if len(explicitBlocks) != 1 || explicitFinish == nil {
		t.Fatalf("explicit completed turnStatus should issue 1 block, got %+v", explicitBlocks)
	}
	explicitFinish(true)

	// 3) 曾观测为 completed 的 turn 在超出 maxTrackedTurnOutcomes 被淘汰后，必须重新 fail-closed。
	f.policy.recordTurnOutcome("thread-a2ui", "turn-evicted", "completed")
	okBlocks, okFinish := queryItems(t, 104, "turn-evicted", nil)
	if len(okBlocks) != 1 || okFinish == nil {
		t.Fatalf("observed completed turn should issue 1 block before eviction, got %+v", okBlocks)
	}
	okFinish(true)

	for i := 0; i < maxTrackedTurnOutcomes; i++ {
		f.policy.recordTurnOutcome("thread-a2ui", fmt.Sprintf("turn-fill-%d", i), "completed")
	}
	if blocks, finish := queryItems(t, 105, "turn-evicted", nil); len(blocks) != 0 || finish != nil {
		t.Fatalf("evicted turn in thread/items/list must fail closed, got %+v", blocks)
	}
}

func TestHTMLArtifactVisitHTMLHistorySkipsNonCompletedTurns(t *testing.T) {
	result := map[string]any{
		"data": []any{
			map[string]any{
				"id":     "turn-failed",
				"status": "failed",
				"items":  []any{map[string]any{"id": "item-failed", "type": "agentMessage"}},
			},
			map[string]any{
				"id":     "turn-interrupted",
				"status": "interrupted",
				"items":  []any{map[string]any{"id": "item-interrupted", "type": "agentMessage"}},
			},
			map[string]any{
				"id":     "turn-in-progress",
				"status": "inProgress",
				"items":  []any{map[string]any{"id": "item-in-progress", "type": "agentMessage"}},
			},
			map[string]any{
				"id":     "turn-completed",
				"status": "completed",
				"items":  []any{map[string]any{"id": "item-completed", "type": "agentMessage"}},
			},
			map[string]any{
				"id":    "turn-no-status",
				"items": []any{map[string]any{"id": "item-no-status", "type": "agentMessage"}},
			},
		},
	}
	var seen []string
	visitHTMLHistory(result, appServerGatewayPendingHistoryRequest{
		method:   "thread/turns/list",
		threadID: "thread-fork",
	}, func(turnID string, item map[string]any) {
		id, _ := item["id"].(string)
		seen = append(seen, turnID+":"+id)
	})
	want := []string{"turn-completed:item-completed", "turn-no-status:item-no-status"}
	if len(seen) != len(want) || seen[0] != want[0] || seen[1] != want[1] {
		t.Fatalf("visitHTMLHistory must skip non-completed turns: got %v want %v", seen, want)
	}
}
