package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/google/uuid"
)

func TestTailcatActivationRollbackCannotDisableNewLocalRelayChoice(t *testing.T) {
	server, sidecar, _ := newLinkTestServer(t)
	server.router.tailcatLocalToken = "local-only-token"
	sidecar.status.Enabled, sidecar.status.Running = false, false

	id := uuid.NewString()
	response := httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodPost, tailcatActivationPath, map[string]string{"request_id": id}))
	if response.Code != http.StatusAccepted {
		t.Fatalf("启用请求未登记：%d %s", response.Code, response.Body.String())
	}
	server.router.tailcatActivation.wg.Wait()
	response = httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodGet, tailcatActivationPath+"/"+id, nil))
	var result tailcatActivationResult
	if err := json.Unmarshal(response.Body.Bytes(), &result); err != nil || result.State != "completed" {
		t.Fatalf("夹具启用未完成：%+v err=%v", result, err)
	}

	// 电脑通过正常本机入口主动退出托管，保留内置连接并使用自建中继。
	sidecar.configureApplies = true
	local := tailcatRelaySetResponse(t, server, "custom", "https://fixture.example.invalid/map")
	if local.Code != http.StatusOK || !sidecar.status.Enabled || sidecar.status.Mode != config.TailcatModeSelfHosted {
		t.Fatalf("本机切换未完成：status=%d %s", local.Code, local.Body.String())
	}
	before := sidecar.status
	stops := sidecar.stopCalls

	response = httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodPost, tailcatActivationPath+"/"+id+"/rollback", nil))
	if response.Code != http.StatusConflict {
		t.Fatalf("旧启用操作不能覆盖更新的本机选择：status=%d %s", response.Code, response.Body.String())
	}
	if sidecar.status != before || sidecar.stopCalls != stops {
		t.Fatalf("旧回滚更改了当前连接：%+v", sidecar.status)
	}
	// 冲突没有执行任何回滚，仍保留原操作的历史结论。
	after := httptest.NewRecorder()
	server.handler.ServeHTTP(after, authedRequest(t, http.MethodGet, tailcatActivationPath+"/"+id, nil))
	var unchanged tailcatActivationResult
	if err := json.Unmarshal(after.Body.Bytes(), &unchanged); err != nil ||
		unchanged.State != "completed" || unchanged.Result == nil || result.Result == nil ||
		unchanged.Result.PairURL != result.Result.PairURL {
		t.Fatalf("未执行回滚时不能改写原结论：state=%s err=%v", unchanged.State, err)
	}
}

// 恢复模式成功、停止进程失败时，重试应认领本次回滚留下的部分状态。
func TestTailcatActivationRollbackRetriesOwnedPartialStateWithoutOldLink(t *testing.T) {
	server, sidecar, _ := newLinkTestServer(t)
	sidecar.status.Enabled, sidecar.status.Running = false, false
	id := uuid.NewString()
	response := httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodPost, tailcatActivationPath, map[string]string{"request_id": id}))
	if response.Code != http.StatusAccepted {
		t.Fatalf("启用请求未登记：%d %s", response.Code, response.Body.String())
	}
	server.router.tailcatActivation.wg.Wait()
	sidecar.stopHook = func(context.Context) error {
		if sidecar.stopCalls == 1 {
			return errors.New("fixture-stop-failed")
		}
		sidecar.status.Enabled, sidecar.status.Running = false, false
		return nil
	}

	response = httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodPost, tailcatActivationPath+"/"+id+"/rollback", nil))
	if response.Code != http.StatusServiceUnavailable || sidecar.status.Mode != config.TailcatModeSelfHosted {
		t.Fatalf("夹具未留下部分回滚状态：%d %s", response.Code, response.Body.String())
	}

	response = httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodGet, tailcatActivationPath+"/"+id, nil))
	var result tailcatActivationResult
	if err := json.Unmarshal(response.Body.Bytes(), &result); err != nil || result.Code != "tailcat_activation_rollback_failed" || result.Result != nil {
		t.Fatalf("部分回滚不应返回已撤销的配对链接：state=%s code=%s err=%v", result.State, result.Code, err)
	}

	response = httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodPost, tailcatActivationPath+"/"+id+"/rollback", nil))
	if response.Code != http.StatusOK || sidecar.status.Enabled || sidecar.stopCalls != 2 {
		t.Fatalf("重试未继续恢复关闭状态：%d %s", response.Code, response.Body.String())
	}
}

func TestTailcatActivationPollingHidesLinkDuringRunningRollback(t *testing.T) {
	server, sidecar, _ := newLinkTestServer(t)
	sidecar.status.Enabled, sidecar.status.Running = false, false
	id := uuid.NewString()
	body := map[string]string{"request_id": id}
	response := httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodPost, tailcatActivationPath, body))
	if response.Code != http.StatusAccepted {
		t.Fatalf("启用请求未登记：%d", response.Code)
	}
	server.router.tailcatActivation.wg.Wait()
	response = httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodGet, tailcatActivationPath+"/"+id, nil))
	var original tailcatActivationResult
	if err := json.Unmarshal(response.Body.Bytes(), &original); err != nil ||
		original.State != "completed" || original.Result == nil {
		t.Fatalf("夹具未发布待撤销的链接：state=%s err=%v", original.State, err)
	}

	stopEntered := make(chan struct{})
	unblockStop := make(chan struct{})
	rollbackDone := make(chan struct{})
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(unblockStop) }) }
	sidecar.stopHook = func(context.Context) error {
		close(stopEntered)
		<-unblockStop
		sidecar.status.Enabled, sidecar.status.Running = false, false
		return nil
	}
	rollback := httptest.NewRecorder()
	req := authedRequest(t, http.MethodPost, tailcatActivationPath+"/"+id+"/rollback", nil)
	go func() {
		defer close(rollbackDone)
		server.handler.ServeHTTP(rollback, req)
	}()
	defer func() { release(); <-rollbackDone }()
	select {
	case <-stopEntered:
	case <-time.After(3 * time.Second):
		t.Fatal("回滚尚未进入停止阶段")
	}
	if sidecar.status.Mode != config.TailcatModeSelfHosted || !sidecar.status.Enabled {
		t.Fatalf("夹具应已退出托管并阻塞于停止：mode=%s enabled=%v", sidecar.status.Mode, sidecar.status.Enabled)
	}

	// GET 轮询和断网后重发同一个 request_id 都不能读到旧托管链接。
	for _, read := range []struct {
		method string
		path   string
		body   any
		status int
	}{
		{http.MethodGet, tailcatActivationPath + "/" + id, nil, http.StatusOK},
		{http.MethodPost, tailcatActivationPath, body, http.StatusAccepted},
	} {
		response = httptest.NewRecorder()
		server.handler.ServeHTTP(response, authedRequest(t, read.method, read.path, read.body))
		var result tailcatActivationResult
		if err := json.Unmarshal(response.Body.Bytes(), &result); err != nil ||
			response.Code != read.status || result.ID != id || result.State != "pending" || result.Result != nil {
			t.Errorf("%s 回滚期间应只返回等待状态：status=%d state=%s link=%v err=%v",
				read.method, response.Code, result.State, result.Result != nil, err)
		}
	}

	release()
	<-rollbackDone
	if rollback.Code != http.StatusOK {
		t.Fatalf("回滚未完成：%d", rollback.Code)
	}
	response = httptest.NewRecorder()
	server.handler.ServeHTTP(response, authedRequest(t, http.MethodGet, tailcatActivationPath+"/"+id, nil))
	var terminal tailcatActivationResult
	if err := json.Unmarshal(response.Body.Bytes(), &terminal); err != nil ||
		terminal.State != "failed" || terminal.Code != "tailcat_activation_rolled_back" || terminal.Result != nil {
		t.Fatalf("回滚结束后应返回终态：state=%s code=%s err=%v", terminal.State, terminal.Code, err)
	}
}
