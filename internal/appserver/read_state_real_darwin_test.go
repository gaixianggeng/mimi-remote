//go:build darwin

package appserver

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// 仅测官方 App Server 的回执和通知。窗口是否实际刷新仍须在桌面观察。
func TestRealCodexReadStatePropagation(t *testing.T) {
	if os.Getenv("MIMI_TEST_REAL_CODEX_READ_STATE") != "1" {
		t.Skip("仅在显式隔离实测时运行")
	}
	window := 2 * time.Second
	if v := os.Getenv("MIMI_TEST_READ_STATE_WINDOW"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d < time.Second || d > 190*time.Second {
			t.Fatal("MIMI_TEST_READ_STATE_WINDOW 需介于 1s 至 190s 之间")
		}
		window = d
	}
	cli, err := exec.LookPath("codex")
	if err != nil {
		t.Fatal("找不到 Codex CLI")
	}
	peer := os.Getenv("MIMI_TEST_READ_STATE_PEER")
	if peer == "" {
		peer = cli
	} else if !filepath.IsAbs(peer) {
		t.Fatal("MIMI_TEST_READ_STATE_PEER 需要明确指定另一个本地 CLI 的绝对路径")
	}
	t.Run("fromCLI", func(t *testing.T) { checkReadStatePropagation(t, cli, peer, window) })
	if peer != cli {
		t.Run("fromPeer", func(t *testing.T) { checkReadStatePropagation(t, peer, cli, window) })
	}
}

type realReceipt struct {
	Revision    string `json:"revision"`
	FirstUnread *struct {
		Type   string `json:"type"`
		TurnID string `json:"turnId"`
	} `json:"firstUnread"`
}

type realReceiptClient struct {
	*websocket.Conn
	ctx  context.Context
	next int
}

func dialReceiptClient(t *testing.T, ctx context.Context, socket string) *realReceiptClient {
	t.Helper()
	c := dialRealCodexWebSocket(t, ctx, socket)
	t.Cleanup(func() { _ = c.Close() })
	if err := initializeWebSocket(ctx, c); err != nil {
		t.Fatal("测试连接初始化失败")
	}
	return &realReceiptClient{Conn: c, ctx: ctx, next: 1}
}

func (c *realReceiptClient) list(t *testing.T, id string) (realReceipt, int64) {
	t.Helper()
	var result struct {
		Data []struct {
			ID        string `json:"id"`
			UpdatedAt int64  `json:"updatedAt"`
		} `json:"data"`
		ReadStates map[string]realReceipt `json:"readStates"`
	}
	c.next++
	callRealCodexRPC(t, c.ctx, c.Conn, c.next, "thread/list", map[string]any{
		"modelProviders": []string{}, "includedThreadIds": []string{id}, "limit": 1,
	}, &result)
	if len(result.Data) == 0 {
		return realReceipt{}, 0
	}
	if len(result.Data) != 1 || result.Data[0].ID != id || result.Data[0].UpdatedAt == 0 {
		t.Fatal("定向重读返回意外会话或缺少排序时间")
	}
	return result.ReadStates[id], result.Data[0].UpdatedAt
}

func (c *realReceiptClient) nextUnread(t *testing.T, id, previous string) (realReceipt, int64) {
	t.Helper()
	// turn/completed 可以先于新回合进入索引。只等索引就绪，不重发写入。
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(30 * time.Millisecond) {
		state, stamp := c.list(t, id)
		if state.Revision != "" && state.Revision != previous && state.FirstUnread != nil {
			return state, stamp
		}
	}
	t.Fatal("新回合未产生可用的未读回执")
	return realReceipt{}, 0
}

func (c *realReceiptClient) update(t *testing.T, id, previous, op string) (realReceipt, *RPCError) {
	t.Helper()
	var result struct {
		State realReceipt `json:"readState"`
	}
	c.next++
	rpcErr := requestRealCodexRPC(t, c.ctx, c.Conn, c.next, "thread/readState/update", map[string]any{
		"threadId": id, "expectedRevision": previous, "operation": map[string]string{"type": op},
	}, &result)
	return result.State, rpcErr
}

// 两个旁观连接只预读一次列表。另用会话所属连接主动重读，避免将查询结果当成推送。
type receiptObservation struct {
	at     time.Time
	state  realReceipt
	failed bool
}

func (c *realReceiptClient) observe(id string, deadline time.Time) <-chan receiptObservation {
	out := make(chan receiptObservation, 1)
	go func() {
		defer close(out)
		if err := c.SetReadDeadline(deadline); err != nil {
			out <- receiptObservation{failed: true}
			return
		}
		for {
			var frame wireMessage
			err := c.ReadJSON(&frame)
			at := time.Now()
			if err != nil {
				var timeout net.Error
				if !errors.As(err, &timeout) || !timeout.Timeout() || at.Before(deadline) {
					out <- receiptObservation{failed: true}
				}
				return
			}
			if frame.Method != "thread/readState/changed" {
				continue
			}
			var p struct {
				ThreadID string      `json:"threadId"`
				State    realReceipt `json:"readState"`
			}
			if json.Unmarshal(frame.Params, &p) != nil || p.ThreadID == "" {
				out <- receiptObservation{failed: true}
				return
			}
			if p.ThreadID == id {
				out <- receiptObservation{at: at, state: p.State}
				return
			}
		}
	}()
	return out
}

func notificationDelay(t *testing.T, ch <-chan receiptObservation, start time.Time, want realReceipt, required bool) string {
	t.Helper()
	o, ok := <-ch
	if !ok {
		if required {
			t.Error("同服务的其他连接未收到通知")
		}
		return "未观察到"
	}
	if o.failed {
		t.Fatal("观察连接中断或消息格式异常，不能推断是否推送")
	}
	if !reflect.DeepEqual(o.state, want) {
		t.Fatal("通知与写入确认的回执不一致")
	}
	return o.at.Sub(start).Round(time.Microsecond).String()
}

func checkReadStatePropagation(t *testing.T, writerBin, ownerBin string, window time.Duration) {
	home := shortSharedLocalCodexHome(t)
	model := newRealCodexMockModel()
	t.Cleanup(model.Close)
	writeRealCodexMockConfig(t, home, model.URL)
	a, b := filepath.Join(home, "a.sock"), filepath.Join(home, "b.sock")
	t.Cleanup(startRealCodexSocketServer(t, writerBin, home, a))
	t.Cleanup(startRealCodexSocketServer(t, ownerBin, home, b))
	ctx, cancel := context.WithTimeout(t.Context(), 2*window+time.Minute)
	t.Cleanup(cancel)
	writer := dialReceiptClient(t, ctx, a)
	owner := dialReceiptClient(t, ctx, b)
	id := startRealCodexThread(t, ctx, owner.Conn, 101, t.TempDir())
	materializeRealCodexThread(t, ctx, owner.Conn, 102, id)
	state, stamp := writer.nextUnread(t, id, "")
	for _, op := range []string{"read", "unread"} {
		same := dialReceiptClient(t, ctx, a)
		other := dialReceiptClient(t, ctx, b)
		for _, peer := range []*realReceiptClient{same, other, owner} {
			if before, ts := peer.list(t, id); !reflect.DeepEqual(before, state) || ts != stamp {
				t.Fatal("更新前各连接的回执或排序时间不一致")
			}
		}
		start := time.Now()
		local := same.observe(id, start.Add(window))
		remote := other.observe(id, start.Add(window))
		updated, rpcErr := writer.update(t, id, state.Revision, op)
		ack := time.Since(start)
		if rpcErr != nil {
			t.Fatalf("%s 写入失败，错误码 %d", op, rpcErr.Code)
		}
		if updated.Revision == "" || updated.Revision == state.Revision || (updated.FirstUnread != nil) != (op == "unread") {
			t.Fatalf("%s 未返回预期的新回执", op)
		}
		read, ts := owner.list(t, id)
		reread := time.Since(start)
		if !reflect.DeepEqual(read, updated) || ts != stamp {
			t.Fatalf("%s 后独立服务首读不一致或会话排序时间改变", op)
		}
		sameDelay := notificationDelay(t, local, start, updated, true)
		otherDelay := notificationDelay(t, remote, start, updated, false)
		t.Logf("%s 观察窗=%s 写入确认=%s 独立首读=%s 同服务通知=%s 跨服务通知=%s",
			op, window, ack.Round(time.Microsecond), reread.Round(time.Microsecond), sameDelay, otherDelay)
		if final, ts := writer.list(t, id); !reflect.DeepEqual(final, updated) || ts != stamp {
			t.Fatalf("%s 观察期结束时回执或排序时间改变", op)
		}
		state = updated
	}
	materializeRealCodexThread(t, ctx, owner.Conn, 103, id)
	latest, _ := owner.nextUnread(t, id, state.Revision)
	_, conflict := writer.update(t, id, state.Revision, "read")
	var data struct {
		Reason string `json:"reason"`
	}
	if conflict == nil || json.Unmarshal(conflict.Data, &data) != nil || data.Reason != "readStateConflict" {
		t.Fatal("旧版本标已读没有返回 readStateConflict")
	}
	if current, _ := owner.list(t, id); !reflect.DeepEqual(current, latest) {
		t.Fatal("冲突后新回合未读回执被改写")
	}
}
