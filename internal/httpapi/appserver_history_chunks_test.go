package httpapi

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func TestHistoryPageChunksRoundTrip(t *testing.T) {
	for _, method := range []string{"thread/turns/list", "thread/items/list"} {
		t.Run(method, func(t *testing.T) {
			p, _ := newCodexInboundPolicyForTest(t)
			p.router.historyOutput = newAppServerHistoryOutputStore()
			request := []byte(fmt.Sprintf(`{"id":"page","method":%q,"params":{"threadId":"allowed","turnId":"turn","itemsView":"summary","limit":1,"mimiHistoryChunks":true}}`, method))
			sent, err := p.validateClientFrame(websocket.TextMessage, request)
			if err != nil || bytes.Contains(sent, []byte("mimiHistoryChunks")) {
				t.Fatalf("分块能力只允许在 gateway 本地使用，err=%v", err)
			}
			// 正文内含重复块，且一个中文字符跨越块边界。
			prefix := `{"data":[{"id":"turn","status":"completed","items":[{"id":"item","type":"agentMessage","text":"`
			suffix := `"}]}],"nextCursor":"next"}`
			if method == "thread/items/list" {
				prefix = `{"data":[{"turnId":"turn","item":{"id":"item","type":"agentMessage","text":"`
				suffix = `"}}],"nextCursor":"next"}`
			}
			result := prefix + strings.Repeat("a", historyPageChunkBytes-len(prefix)-1) + "中" + strings.Repeat("x", 5<<20) + suffix
			payload := []byte(`{"jsonrpc":"2.0","id":"page","result":` + result + "}")
			rewritten, forward, err := p.observeUpstreamFrame(websocket.TextMessage, payload)
			if !forward || err != nil || len(rewritten) > 2048 {
				t.Fatalf("单条超限应返回小型清单，forward=%v bytes=%d err=%v", forward, len(rewritten), err)
			}
			if p.isHistoryTurnCompletedForA2UI("allowed", "turn") != (method == "thread/turns/list") {
				t.Fatal("分块轮次页必须保留终态，单独的明细页不能证明轮次已完成")
			}
			var envelope struct {
				ID     string `json:"id"`
				Result struct {
					Page historyPageManifest `json:"mimiHistoryPage"`
				} `json:"result"`
			}
			if json.Unmarshal(rewritten, &envelope) != nil || envelope.ID != "page" {
				t.Fatal("必须保留原 RPC id")
			}
			page := envelope.Result.Page
			if page.ByteCount != len(result) || len(page.IDs) != 12 || page.IDs[2] != page.IDs[3] {
				t.Fatal("清单必须包含有序的完整分块，重复块也要按序列出")
			}
			var got []byte
			for i, id := range page.IDs {
				rec := httptest.NewRecorder()
				req := httptest.NewRequest(http.MethodGet, "/api/app-server/history-output/"+id, nil)
				p.router.appServerHistoryOutputHandler(rec, req)
				var part fileReadResponse
				if rec.Code != http.StatusOK || json.Unmarshal(rec.Body.Bytes(), &part) != nil || part.Path != appServerHistoryOutputURLPrefix+id {
					t.Fatalf("第 %d 块无法通过已有历史输出接口读取", i)
				}
				b, err := base64.StdEncoding.DecodeString(part.ContentBase64)
				want := min(512<<10, len(result)-len(got))
				if err != nil || part.Size != int64(want) || len(b) != want {
					t.Fatalf("第 %d 块长度错误", i)
				}
				got = append(got, b...)
			}
			digest := sha256.Sum256(got)
			if string(got) != result || page.SHA256 != hex.EncodeToString(digest[:]) {
				t.Fatal("完整 JSON、游标和摘要必须一致")
			}
			if p.router.gatewayHistoryGlobalBudget.responseBytes != int64(len(payload)) || len(p.historyContinuations) != 1 {
				t.Fatal("分块不能跳过响应预算或丢失续页")
			}
			if len(p.pendingHistory) != 0 || len(p.pendingThreads) != 0 {
				t.Fatal("在途登记应已完成")
			}
		})
	}
}

func TestHistoryPageChunksKeepNormalOutputReferences(t *testing.T) {
	p, _ := newCodexInboundPolicyForTest(t)
	p.router.historyOutput = newAppServerHistoryOutputStore()
	sent := []byte(`{"id":4,"method":"thread/turns/list","params":{"threadId":"allowed","limit":1,"mimiHistoryChunks":true}}`)
	if _, err := p.validateClientFrame(websocket.TextMessage, sent); err != nil {
		t.Fatal(err)
	}
	text := strings.Repeat("a", (5<<20)+1)
	tool := strings.Repeat("b", 10<<10)
	payload := []byte(fmt.Sprintf(`{"id":4,"result":{"data":[{"id":"turn","items":[{"type":"agentMessage","id":"text","text":%q},{"type":"commandExecution","id":"tool","aggregatedOutput":%q}]}],"nextCursor":null}}`, text, tool))
	reply, forward, err := p.observeUpstreamFrame(websocket.TextMessage, payload)
	if !forward || err != nil {
		t.Fatalf("超限混合页应分块，err=%v", err)
	}
	var envelope struct {
		Result struct {
			Page historyPageManifest `json:"mimiHistoryPage"`
		} `json:"result"`
	}
	if json.Unmarshal(reply, &envelope) != nil {
		t.Fatal("无效清单")
	}
	var result []byte
	for _, id := range envelope.Result.Page.IDs {
		part, ok := p.router.historyOutput.get(id)
		if !ok {
			t.Fatal("缺失历史块")
		}
		result = append(result, part.data...)
	}
	if !bytes.Contains(result, []byte(text)) || !bytes.Contains(result, []byte("historyOutputRef")) || bytes.Contains(result, []byte(tool)) {
		t.Fatal("必须分块读取改写后的内容，保留正文与工具输出引用")
	}
}

func TestHistoryPageChunksRequireAuthorizedSinglePage(t *testing.T) {
	orig := appServerGatewayHistoryResponseCapBytes
	appServerGatewayHistoryResponseCapBytes = 1024
	t.Cleanup(func() { appServerGatewayHistoryResponseCapBytes = orig })
	for _, tc := range []struct {
		name        string
		consent     string
		limit       int
		turn        string
		thread      string
		replaceSink bool
		noSpace     bool
	}{
		{"oldClient", "", 1, "turn", "allowed", false, false},
		{"wrongType", `,"mimiHistoryChunks":"true"`, 1, "turn", "allowed", false, false},
		{"multiple", `,"mimiHistoryChunks":true`, 2, "turn", "allowed", false, false},
		{"wrongTurn", `,"mimiHistoryChunks":true`, 1, "different", "allowed", false, false},
		{"wrongThread", `,"mimiHistoryChunks":true`, 1, "turn", "different", false, false},
		{"cacheFull", `,"mimiHistoryChunks":true`, 1, "turn", "allowed", false, true},
		{"sinkChanged", `,"mimiHistoryChunks":true`, 1, "turn", "allowed", true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, _ := newCodexInboundPolicyForTest(t)
			p.router.historyOutput = newAppServerHistoryOutputStore()
			if tc.noSpace {
				p.router.historyOutput.maxBytes = 1
			}
			gen := uint64(10)
			p.currentSinkGen = func() uint64 { return gen }
			request := []byte(fmt.Sprintf(`{"id":1,"method":"thread/items/list","params":{"threadId":"allowed","turnId":"turn","limit":%d%s}}`, tc.limit, tc.consent))
			if _, err := p.validateClientFrameForSink(context.Background(), websocket.TextMessage, request, gen); err != nil {
				t.Fatal(err)
			}
			if tc.replaceSink {
				gen++
			}
			response := []byte(fmt.Sprintf(`{"id":1,"result":{"threadId":%q,"data":[{"turnId":%q,"item":{"id":"item","type":"agentMessage","text":%q}}],"nextCursor":"next"}}`, tc.thread, tc.turn, strings.Repeat("x", 2048)))
			_, forward, err := p.observeUpstreamFrame(websocket.TextMessage, response)
			if forward || (!tc.replaceSink && (err == nil || !err.historyResponseBlocked)) {
				t.Fatalf("未满足分块条件时必须保留阻断，forward=%v err=%v", forward, err)
			}
			store := p.router.historyOutput
			if store.totalBytesForTest() != 0 || store.reservedEntries != 0 || p.router.gatewayHistoryGlobalBudget.responseBytes != 0 || len(p.historyContinuations) != 0 {
				t.Fatal("拒绝和过期不得遗留分块、预算或续页")
			}
		})
	}
}

func TestHistoryPageChunksDoNotTrustUpstreamManifest(t *testing.T) {
	for _, result := range []string{
		`{"mimiHistoryPage":{"ids":["fake"]}}`,
		`{"\u006dimiHistoryPage":{"ids":["fake"]}}`,
	} {
		p, _ := newCodexInboundPolicyForTest(t)
		request := []byte(`{"id":1,"method":"thread/turns/list","params":{"threadId":"allowed","limit":1,"mimiHistoryChunks":true}}`)
		if _, err := p.validateClientFrame(websocket.TextMessage, request); err != nil {
			t.Fatal(err)
		}
		if _, forward, err := p.observeUpstreamFrame(websocket.TextMessage, []byte(`{"id":1,"result":`+result+"}")); forward || err == nil {
			t.Fatal("上游不得指示客户端自动读取输出缓存")
		}
		if _, err := p.validateClientFrame(websocket.TextMessage, request); err != nil {
			t.Fatal(err)
		}
		ordinary := []byte(`{"id":1,"result":{"data":[{"id":"turn","items":[{"type":"agentMessage","text":"mimiHistoryPage"}]}],"nextCursor":null}}`)
		if payload, forward, err := p.observeUpstreamFrame(websocket.TextMessage, ordinary); !forward || err != nil || !bytes.Equal(payload, ordinary) {
			t.Fatal("普通正文含清单字段名时必须正常透传")
		}
	}
}
