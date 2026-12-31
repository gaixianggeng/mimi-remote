package tunnel

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/tailscale/tailcat"
	"tailscale.com/ipn/ipnstate"
)

type stubTunnelClient struct {
	ping    func(context.Context) error
	disco   func(context.Context) (*ipnstate.PingResult, error)
	dial    func(context.Context, uint16) (net.Conn, error)
	closeFn func() error
	closes  atomic.Int32
}

func (c *stubTunnelClient) Ping(ctx context.Context) (tailcat.PingResult, error) {
	if c.ping != nil {
		return tailcat.PingResult{}, c.ping(ctx)
	}
	return tailcat.PingResult{}, nil
}
func (c *stubTunnelClient) DiscoPing(ctx context.Context) (*ipnstate.PingResult, error) {
	if c.disco != nil {
		return c.disco(ctx)
	}
	return &ipnstate.PingResult{DERPRegionID: 1, DERPRegionCode: "test"}, nil
}
func (c *stubTunnelClient) DialTCPPort(ctx context.Context, port uint16) (net.Conn, error) {
	if c.dial != nil {
		return c.dial(ctx, port)
	}
	return nil, errors.New("test dial unavailable")
}
func (c *stubTunnelClient) Close() error {
	c.closes.Add(1)
	if c.closeFn != nil {
		return c.closeFn()
	}
	return nil
}

func newStubForwarder(t *testing.T, initial tunnelClient, factory func() tunnelClient) *Forwarder {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	f := newForwarder(listener, initial, factory)
	t.Cleanup(func() { f.Close() })
	go f.accept(8787)
	return f
}

func awaitSignal(t *testing.T, ch <-chan struct{}) {
	t.Helper()
	select {
	case <-ch:
	case <-time.After(5 * time.Second):
		t.Fatal("等待测试同步超时")
	}
}

func TestForwarderRecoveryIsSharedAndClosesOldBeforeCreatingNew(t *testing.T) {
	closeStarted, releaseClose := make(chan struct{}), make(chan struct{})
	oldClosed := atomic.Bool{}
	initial := &stubTunnelClient{closeFn: func() error {
		close(closeStarted)
		<-releaseClose
		oldClosed.Store(true)
		return nil
	}}
	next := &stubTunnelClient{}
	var created atomic.Int32
	f := newStubForwarder(t, initial, func() tunnelClient {
		if !oldClosed.Load() {
			t.Error("旧引擎未关闭就创建了相同身份的新引擎")
		}
		created.Add(1)
		return next
	})
	old := f.current
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var wg sync.WaitGroup
	for i := 0; i < 24; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			recovered, err := f.recoverClient(ctx, old)
			if err != nil {
				t.Error(err)
				return
			}
			if recovered.transport != next {
				t.Error("并发调用未得到相同的新引擎")
			}
		}()
	}
	awaitSignal(t, closeStarted)
	if created.Load() != 0 {
		t.Fatal("关闭旧引擎期间启动了新引擎")
	}
	close(releaseClose)
	wg.Wait()
	if created.Load() != 1 || initial.closes.Load() != 1 {
		t.Fatal("并发失败触发了重复重建")
	}
	// 迟到的失败属于旧一代，不能再次关闭已恢复的引擎。
	if _, err := f.recoverClient(ctx, old); err != nil {
		t.Fatal(err)
	}
	if created.Load() != 1 || next.closes.Load() != 0 {
		t.Fatal("旧请求错误破坏了已恢复的引擎")
	}
}

func TestForwarderRecoverySurvivesOneWaiterCancellation(t *testing.T) {
	pingStarted, releasePing := make(chan struct{}), make(chan struct{})
	next := &stubTunnelClient{ping: func(ctx context.Context) error {
		close(pingStarted)
		select {
		case <-releasePing:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}}
	f := newStubForwarder(t, &stubTunnelClient{}, func() tunnelClient { return next })
	old := f.current
	ctx, cancel := context.WithCancel(context.Background())
	result := make(chan error, 1)
	go func() { _, err := f.recoverClient(ctx, old); result <- err }()
	awaitSignal(t, pingStarted)
	cancel()
	if err := <-result; !errors.Is(err, context.Canceled) {
		t.Fatalf("取消返回 %v", err)
	}
	close(releasePing)
	ctx, stop := context.WithTimeout(context.Background(), 5*time.Second)
	defer stop()
	recovered, err := f.clientForRequest(ctx)
	if err != nil || recovered.transport != next {
		t.Fatalf("其他请求不能继续共享恢复：%v", err)
	}
}

func TestForwarderCloseCancelsRecoveryAndReleasesLocalConnections(t *testing.T) {
	pingStarted := make(chan struct{})
	next := &stubTunnelClient{ping: func(ctx context.Context) error {
		close(pingStarted)
		<-ctx.Done()
		return ctx.Err()
	}}
	initial := &stubTunnelClient{disco: func(context.Context) (*ipnstate.PingResult, error) {
		return nil, errors.New("engine unavailable")
	}}
	f := newStubForwarder(t, initial, func() tunnelClient { return next })
	local, err := net.Dial("tcp", f.listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer local.Close()
	awaitSignal(t, pingStarted)
	closed := make(chan struct{})
	go func() { f.Close(); close(closed) }()
	awaitSignal(t, closed)
	if next.closes.Load() != 1 || initial.closes.Load() != 1 {
		t.Fatal("关闭后仍有引擎未释放")
	}
	local.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := local.Read(make([]byte, 1)); err == nil {
		t.Fatal("关闭后本地连接仍然开放")
	} else if timeout, ok := err.(net.Error); ok && timeout.Timeout() {
		t.Fatal("关闭未及时释放本地连接")
	}
	if _, err := f.clientForRequest(context.Background()); !errors.Is(err, net.ErrClosed) {
		t.Fatalf("关闭后仍可获取引擎：%v", err)
	}
}

func TestForwarderRecoveryFailureIsBoundedAndLaterRequestCanRetry(t *testing.T) {
	offline := errors.New("server offline")
	failed := &stubTunnelClient{ping: func(ctx context.Context) error {
		if _, ok := ctx.Deadline(); !ok {
			t.Error("恢复没有超时边界")
		}
		return offline
	}}
	next := &stubTunnelClient{}
	var created atomic.Int32
	f := newStubForwarder(t, &stubTunnelClient{}, func() tunnelClient {
		if created.Add(1) == 1 {
			return failed
		}
		return next
	})
	if _, err := f.recoverClient(context.Background(), f.current); !errors.Is(err, offline) {
		t.Fatalf("恢复错误为 %v", err)
	}
	for i := 0; i < 10; i++ {
		if _, err := f.clientForRequest(context.Background()); !errors.Is(err, offline) {
			t.Fatalf("离线错误为 %v", err)
		}
	}
	if created.Load() != 1 || failed.closes.Load() != 1 {
		t.Fatal("离线请求产生重建风暴或泄漏引擎")
	}
	time.Sleep(forwarderRecoveryCooldown)
	recovered, err := f.clientForRequest(context.Background())
	if err != nil || recovered.transport != next || created.Load() != 2 {
		t.Fatalf("离线后无法再次恢复：%v", err)
	}
}

func TestForwarderRecoversBeforeSendingAndDoesNotTreatHTTPAuthAsTunnelFailure(t *testing.T) {
	var received atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		received.Add(1)
		body, _ := io.ReadAll(r.Body)
		if string(body) != "one message" {
			t.Errorf("请求内容为 %q", body)
		}
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer server.Close()
	target, _ := url.Parse(server.URL)
	next := &stubTunnelClient{dial: func(ctx context.Context, _ uint16) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", target.Host)
	}}
	var created atomic.Int32
	initial := &stubTunnelClient{disco: func(context.Context) (*ipnstate.PingResult, error) {
		return nil, errors.New("engine unavailable")
	}}
	f := newStubForwarder(t, initial, func() tunnelClient { created.Add(1); return next })
	client := &http.Client{Timeout: 5 * time.Second}
	response, err := client.Post(f.Endpoint(), "text/plain", strings.NewReader("one message"))
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusUnauthorized || received.Load() != 1 || created.Load() != 1 {
		t.Fatal("请求被重发或鉴权错误触发了重建")
	}
}

func TestForwarderNeverReplaysBytesAfterEstablishedStreamFails(t *testing.T) {
	readDone := make(chan []byte, 1)
	initial := &stubTunnelClient{dial: func(context.Context, uint16) (net.Conn, error) {
		proxy, remote := net.Pipe()
		go func() {
			defer remote.Close()
			body := make([]byte, len("one message"))
			_, err := io.ReadFull(remote, body)
			if err != nil {
				readDone <- nil
				return
			}
			readDone <- body
			// 远端已接收消息，但没有返回结果就断开。
		}()
		return proxy, nil
	}}
	var created atomic.Int32
	f := newStubForwarder(t, initial, func() tunnelClient { created.Add(1); return &stubTunnelClient{} })
	local, err := net.Dial("tcp", f.listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer local.Close()
	local.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.WriteString(local, "one message"); err != nil {
		t.Fatal(err)
	}
	_, err = local.Read(make([]byte, 1))
	if !errors.Is(err, io.EOF) {
		t.Fatalf("连接断开结果为 %v", err)
	}
	if body := <-readDone; string(body) != "one message" {
		t.Fatal("远端未收到预期消息")
	}
	if created.Load() != 0 {
		t.Fatal("已转发业务字节后触发自动重建重放")
	}
}

func TestForwarderMonitorRecoversAnEstablishedSilentConnection(t *testing.T) {
	var probes atomic.Int32
	initial := &stubTunnelClient{disco: func(context.Context) (*ipnstate.PingResult, error) {
		probes.Add(1)
		return nil, errors.New("peer disappeared")
	}}
	next := &stubTunnelClient{}
	f := newStubForwarder(t, initial, func() tunnelClient { return next })
	// 无活动连接时不探测，也不为未使用的隧道重建引擎。
	f.checkActiveClient()
	if probes.Load() != 0 {
		t.Fatal("闲置隧道仍在发送探测")
	}
	local, remote := net.Pipe()
	defer remote.Close()
	f.mu.Lock()
	f.connections[local] = f.current
	f.mu.Unlock()
	f.checkActiveClient()
	remote.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := remote.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		t.Fatalf("失效的旧连接未释放：%v", err)
	}
	recovered, err := f.clientForRequest(context.Background())
	if err != nil || recovered.transport != next || probes.Load() != 2 {
		t.Fatalf("存活探测未恢复连接：%v", err)
	}
}

func TestForwarderMonitorKeepsEngineAfterTransientProbeFailure(t *testing.T) {
	var probes atomic.Int32
	initial := &stubTunnelClient{disco: func(context.Context) (*ipnstate.PingResult, error) {
		if probes.Add(1) == 1 {
			return nil, errors.New("transient probe failure")
		}
		return &ipnstate.PingResult{DERPRegionID: 1}, nil
	}}
	var created atomic.Int32
	f := newStubForwarder(t, initial, func() tunnelClient {
		created.Add(1)
		return &stubTunnelClient{}
	})
	local, remote := net.Pipe()
	defer local.Close()
	defer remote.Close()
	f.mu.Lock()
	f.connections[local] = f.current
	f.mu.Unlock()

	f.checkActiveClient()
	if probes.Load() != 2 || created.Load() != 0 || initial.closes.Load() != 0 {
		t.Fatal("单次探测失败后仍重建了健康引擎")
	}
	if f.current == nil || f.current.transport != initial {
		t.Fatal("瞬态探测失败改变了当前引擎")
	}
	readDone := make(chan error, 1)
	go func() {
		_, err := activeRead(local)
		readDone <- err
	}()
	if _, err := remote.Write([]byte("x")); err != nil {
		t.Fatalf("瞬态探测失败关闭了活动流：%v", err)
	}
	if err := <-readDone; err != nil {
		t.Fatalf("活动流读取失败：%v", err)
	}
}

func TestForwarderDiscoPingKeepsEngineAfterTransientProbeFailure(t *testing.T) {
	var probes atomic.Int32
	initial := &stubTunnelClient{disco: func(context.Context) (*ipnstate.PingResult, error) {
		if probes.Add(1) == 1 {
			return nil, errors.New("transient probe failure")
		}
		return &ipnstate.PingResult{DERPRegionID: 1, DERPRegionCode: "test"}, nil
	}}
	var created atomic.Int32
	f := newStubForwarder(t, initial, func() tunnelClient {
		created.Add(1)
		return &stubTunnelClient{}
	})

	result, err := f.DiscoPing(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if result.Path != "derp" || probes.Load() != 2 {
		t.Fatalf("二次探测结果异常：result=%+v probes=%d", result, probes.Load())
	}
	if created.Load() != 0 || initial.closes.Load() != 0 || f.current.transport != initial {
		t.Fatal("公开诊断的单次错误重建了健康引擎")
	}
}

func TestForwarderTransientDialFailureKeepsActiveStreamsOnSlowPath(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	target, _ := url.Parse(server.URL)
	var dials atomic.Int32
	initial := &stubTunnelClient{
		dial: func(ctx context.Context, _ uint16) (net.Conn, error) {
			if dials.Add(1) == 1 {
				return nil, errors.New("transient dial failure")
			}
			return (&net.Dialer{}).DialContext(ctx, "tcp", target.Host)
		},
		disco: func(ctx context.Context) (*ipnstate.PingResult, error) {
			select {
			case <-time.After(2 * time.Second):
				return &ipnstate.PingResult{DERPRegionID: 1}, nil
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		},
	}
	var created atomic.Int32
	f := newStubForwarder(t, initial, func() tunnelClient {
		created.Add(1)
		return &stubTunnelClient{}
	})
	active, remote := net.Pipe()
	defer active.Close()
	defer remote.Close()
	f.mu.Lock()
	f.connections[active] = f.current
	f.mu.Unlock()

	client := &http.Client{Timeout: 5 * time.Second}
	response, err := client.Get(f.Endpoint())
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusNoContent || dials.Load() != 2 {
		t.Fatalf("瞬态拨号失败后请求未恢复：status=%d dials=%d", response.StatusCode, dials.Load())
	}
	if created.Load() != 0 || initial.closes.Load() != 0 {
		t.Fatal("瞬态拨号失败重建了健康引擎")
	}
	readDone := make(chan error, 1)
	go func() {
		_, err := activeRead(active)
		readDone <- err
	}()
	if _, err := remote.Write([]byte("x")); err != nil {
		t.Fatalf("瞬态拨号失败关闭了其他活动流：%v", err)
	}
	if err := <-readDone; err != nil {
		t.Fatalf("其他活动流读取失败：%v", err)
	}
}

func TestConfirmClientAliveRetriesLostProbeWithinOriginalBudget(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var probes atomic.Int32
		firstDone := make(chan struct{})
		client := &stubTunnelClient{disco: func(ctx context.Context) (*ipnstate.PingResult, error) {
			if probes.Add(1) == 1 {
				defer close(firstDone)
				<-ctx.Done()
				return nil, ctx.Err()
			}
			return &ipnstate.PingResult{DERPRegionID: 1}, nil
		}}
		started := time.Now()
		if err := confirmClientAlive(t.Context(), &forwarderClient{transport: client}); err != nil {
			t.Fatal(err)
		}
		<-firstDone
		if elapsed := time.Since(started); elapsed != forwarderAttemptTimeout/2 {
			t.Fatalf("丢包后补发探测耗时 %s", elapsed)
		}
	})
}

func TestConfirmClientAliveBoundsBothUnansweredProbes(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var probes atomic.Int32
		client := &stubTunnelClient{disco: func(ctx context.Context) (*ipnstate.PingResult, error) {
			probes.Add(1)
			<-ctx.Done()
			return nil, ctx.Err()
		}}
		started := time.Now()
		err := confirmClientAlive(t.Context(), &forwarderClient{transport: client})
		if !errors.Is(err, context.DeadlineExceeded) || probes.Load() != 2 || time.Since(started) != forwarderAttemptTimeout {
			t.Fatalf("两次无响应的探测没有遵守同一截止时间：err=%v probes=%d elapsed=%s", err, probes.Load(), time.Since(started))
		}
	})
}

func TestForwarderPreservesActiveStreamsWhenDialAndFirstProbeFail(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	var dials, probes, created atomic.Int32
	initial := &stubTunnelClient{
		dial: func(ctx context.Context, _ uint16) (net.Conn, error) {
			if dials.Add(1) == 1 {
				return nil, errors.New("transient dial failure")
			}
			return (&net.Dialer{}).DialContext(ctx, "tcp", server.Listener.Addr().String())
		},
		disco: func(context.Context) (*ipnstate.PingResult, error) {
			if probes.Add(1) == 1 {
				return nil, errors.New("transient probe failure")
			}
			return &ipnstate.PingResult{DERPRegionID: 1}, nil
		},
	}
	f := newStubForwarder(t, initial, func() tunnelClient {
		created.Add(1)
		return &stubTunnelClient{}
	})
	active, remote := net.Pipe()
	defer remote.Close()
	t.Cleanup(func() { active.Close() })
	f.mu.Lock()
	f.connections[active] = f.current
	f.mu.Unlock()

	client := &http.Client{Timeout: 5 * time.Second}
	response, err := client.Get(f.Endpoint())
	if err != nil {
		t.Fatalf("短暂拨号与探测失败后没有复用健康引擎：%v (probes=%d rebuilds=%d)", err, probes.Load(), created.Load())
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusNoContent || dials.Load() != 2 || probes.Load() != 2 {
		t.Fatalf("恢复结果异常：status=%d dials=%d probes=%d", response.StatusCode, dials.Load(), probes.Load())
	}
	if created.Load() != 0 || initial.closes.Load() != 0 {
		t.Fatal("短暂失败重建了健康引擎")
	}

	if err := remote.SetWriteDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	readDone := make(chan error, 1)
	go func() {
		_, err := activeRead(active)
		readDone <- err
	}()
	if _, err := remote.Write([]byte("x")); err != nil {
		t.Fatalf("短暂失败关闭了原有活动流：%v", err)
	}
	if err := <-readDone; err != nil {
		t.Fatalf("原有活动流读取失败：%v", err)
	}
}

func TestForwarderRetriesSecondDialFailedAfterConcurrentRecovery(t *testing.T) {
	var received, oldDials, newDials, created atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		received.Add(1)
		body, _ := io.ReadAll(r.Body)
		if string(body) != "one message" {
			t.Errorf("请求内容为 %q", body)
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	target, _ := url.Parse(server.URL)
	secondDialStarted, releaseSecondDial := make(chan struct{}), make(chan struct{})
	initial := &stubTunnelClient{dial: func(ctx context.Context, _ uint16) (net.Conn, error) {
		switch oldDials.Add(1) {
		case 1:
			return nil, errors.New("transient dial failure")
		case 2:
			close(secondDialStarted)
			select {
			case <-releaseSecondDial:
				return nil, errors.New("stale engine closed")
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		default:
			t.Error("旧引擎发生额外拨号")
			return nil, errors.New("unexpected old engine dial")
		}
	}}
	next := &stubTunnelClient{dial: func(ctx context.Context, _ uint16) (net.Conn, error) {
		newDials.Add(1)
		return (&net.Dialer{}).DialContext(ctx, "tcp", target.Host)
	}}
	f := newStubForwarder(t, initial, func() tunnelClient {
		created.Add(1)
		return next
	})
	endpoint, old := f.Endpoint(), f.current
	requestDone := make(chan error, 1)
	go func() {
		client := &http.Client{Timeout: 5 * time.Second}
		response, err := client.Post(endpoint, "text/plain", strings.NewReader("one message"))
		if err == nil {
			response.Body.Close()
			if response.StatusCode != http.StatusNoContent {
				err = errors.New("响应状态不正确")
			}
		}
		requestDone <- err
	}()
	awaitSignal(t, secondDialStarted)
	if _, err := f.recoverClient(f.ctx, old); err != nil {
		t.Fatal(err)
	}
	close(releaseSecondDial)
	if err := <-requestDone; err != nil {
		t.Fatalf("并发恢复后旧代引擎的拨号错误中断了请求：%v", err)
	}
	if received.Load() != 1 || oldDials.Load() != 2 || initial.closes.Load() != 1 ||
		newDials.Load() != 1 || created.Load() != 1 || f.Endpoint() != endpoint {
		t.Fatal("请求未恰好转发一次、拨号或恢复次数异常，或本地入口改变")
	}
}

func activeRead(connection net.Conn) (byte, error) {
	buffer := []byte{0}
	_, err := io.ReadFull(connection, buffer)
	return buffer[0], err
}

func TestForwarderMonitorPreservesHealthySlowBusinessConnection(t *testing.T) {
	initial := &stubTunnelClient{}
	var created atomic.Int32
	f := newStubForwarder(t, initial, func() tunnelClient { created.Add(1); return &stubTunnelClient{} })
	local, remote := net.Pipe()
	defer remote.Close()
	f.mu.Lock()
	f.connections[local] = f.current
	f.mu.Unlock()
	// 业务流没有返回数据，但 DISCO 存活探测正常，不能关闭它或重发业务。
	f.checkActiveClient()
	if created.Load() != 0 || initial.closes.Load() != 0 {
		t.Fatal("业务静默导致健康连接被销毁")
	}
}

func TestForwarderRetriesSuccessfulDialInvalidatedByRecovery(t *testing.T) {
	for _, completed := range []bool{false, true} {
		name := "recovery_pending"
		if completed {
			name = "recovery_completed"
		}
		t.Run(name, func(t *testing.T) {
			var received, created, dials atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				received.Add(1)
				body, _ := io.ReadAll(r.Body)
				if string(body) != "one message" {
					t.Errorf("请求内容为 %q", body)
				}
				w.WriteHeader(http.StatusNoContent)
			}))
			defer server.Close()
			target, _ := url.Parse(server.URL)
			dialStarted, releaseDial := make(chan struct{}), make(chan struct{})
			pingStarted, releasePing := make(chan struct{}), make(chan struct{})
			staleClosed := make(chan struct{})
			initial := &stubTunnelClient{dial: func(ctx context.Context, _ uint16) (net.Conn, error) {
				close(dialStarted)
				select {
				case <-releaseDial:
				case <-ctx.Done():
					return nil, ctx.Err()
				}
				local, remote := net.Pipe()
				go func() {
					defer remote.Close()
					defer close(staleClosed)
					if n, _ := remote.Read(make([]byte, 1)); n != 0 {
						t.Error("失效连接收到了业务字节")
					}
				}()
				return local, nil
			}}
			next := &stubTunnelClient{
				ping: func(ctx context.Context) error {
					close(pingStarted)
					select {
					case <-releasePing:
						return nil
					case <-ctx.Done():
						return ctx.Err()
					}
				},
				dial: func(ctx context.Context, _ uint16) (net.Conn, error) {
					dials.Add(1)
					return (&net.Dialer{}).DialContext(ctx, "tcp", target.Host)
				},
			}
			f := newStubForwarder(t, initial, func() tunnelClient { created.Add(1); return next })
			endpoint, old := f.Endpoint(), f.current
			requestDone := make(chan error, 1)
			go func() {
				client := &http.Client{Timeout: 5 * time.Second}
				response, err := client.Post(endpoint, "text/plain", strings.NewReader("one message"))
				if err == nil {
					response.Body.Close()
					if response.StatusCode != http.StatusNoContent {
						err = errors.New("响应状态不正确")
					}
				}
				requestDone <- err
			}()
			awaitSignal(t, dialStarted)
			recoveryDone := make(chan error, 1)
			go func() { _, err := f.recoverClient(f.ctx, old); recoveryDone <- err }()
			awaitSignal(t, pingStarted)
			// 显式控制两种时序，避免依赖调度速度碰巧触发竞态。
			if completed {
				close(releasePing)
				if err := <-recoveryDone; err != nil {
					t.Fatal(err)
				}
			}
			close(releaseDial)
			awaitSignal(t, staleClosed)
			if !completed {
				close(releasePing)
				if err := <-recoveryDone; err != nil {
					t.Fatal(err)
				}
			}
			if err := <-requestDone; err != nil {
				t.Fatalf("尚未转发字节的请求被关闭：%v", err)
			}
			if received.Load() != 1 || created.Load() != 1 || dials.Load() != 1 || f.Endpoint() != endpoint {
				t.Fatal("请求未恰好转发一次、重复恢复或本地入口改变")
			}
		})
	}
}

type stubListener struct {
	addr net.Addr
}

func (l stubListener) Accept() (net.Conn, error) { return nil, net.ErrClosed }
func (l stubListener) Close() error              { return nil }
func (l stubListener) Addr() net.Addr            { return l.addr }

func newSynctestForwarder(initial tunnelClient, factory func() tunnelClient) *Forwarder {
	return newForwarder(
		stubListener{addr: &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 49152}},
		initial,
		factory,
	)
}

func TestForwarderDiscoPingHedgesAndStartsRecoveryAtSingleAttemptWindow(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var oldProbes, created atomic.Int32
		started := time.Now()
		var recoveryStartedElapsed time.Duration
		initial := &stubTunnelClient{
			disco: func(ctx context.Context) (*ipnstate.PingResult, error) {
				oldProbes.Add(1)
				<-ctx.Done()
				return nil, ctx.Err()
			},
		}
		next := &stubTunnelClient{
			ping: func(ctx context.Context) error {
				recoveryStartedElapsed = time.Since(started)
				select {
				case <-time.After(6 * time.Second):
					return nil
				case <-ctx.Done():
					return ctx.Err()
				}
			},
			disco: func(ctx context.Context) (*ipnstate.PingResult, error) {
				return &ipnstate.PingResult{
					Endpoint:       "203.0.113.10:41641",
					LatencySeconds: 0.042,
				}, nil
			},
		}
		f := newSynctestForwarder(initial, func() tunnelClient {
			created.Add(1)
			return next
		})
		defer f.Close()
		originalEndpoint := f.Endpoint()

		ctx, cancel := context.WithTimeout(t.Context(), 18*time.Second)
		defer cancel()
		diagnostic, err := f.DiscoPing(ctx)
		if err != nil {
			t.Fatalf("对冲探测 + 原地恢复应成功：%v", err)
		}
		if oldProbes.Load() != 2 {
			t.Fatalf("旧引擎对冲探测次数应为 2，实际 %d", oldProbes.Load())
		}
		if recoveryStartedElapsed != forwarderAttemptTimeout {
			t.Fatalf("recoverClient 应在单个 %s 对冲窗口结束时立即启动，实际在 %s 启动", forwarderAttemptTimeout, recoveryStartedElapsed)
		}
		if created.Load() != 1 || initial.closes.Load() != 1 {
			t.Fatalf("应原地重建恰好一次：created=%d oldCloses=%d", created.Load(), initial.closes.Load())
		}
		if f.Endpoint() != originalEndpoint {
			t.Fatalf("原地恢复不得改变本地 loopback 端口：before=%s after=%s", originalEndpoint, f.Endpoint())
		}
		if diagnostic.Path != "direct" || diagnostic.LatencyMillis != 42 {
			t.Fatalf("恢复后诊断结果异常：%+v", diagnostic)
		}
	})
}

func TestForwarderDiscoPingReturnsSlowFirstProbeWithinHedgedWindow(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var probes, created atomic.Int32
		secondCancelled := make(chan struct{})
		initial := &stubTunnelClient{
			disco: func(ctx context.Context) (*ipnstate.PingResult, error) {
				if probes.Add(1) == 1 {
					select {
					case <-time.After(2 * time.Second):
						return &ipnstate.PingResult{
							Endpoint:       "203.0.113.20:41641",
							LatencySeconds: 0.088,
						}, nil
					case <-ctx.Done():
						return nil, ctx.Err()
					}
				}
				defer close(secondCancelled)
				<-ctx.Done()
				return nil, ctx.Err()
			},
		}
		f := newSynctestForwarder(initial, func() tunnelClient {
			created.Add(1)
			return &stubTunnelClient{}
		})
		defer f.Close()

		started := time.Now()
		diagnostic, err := f.DiscoPing(t.Context())
		if err != nil {
			t.Fatalf("慢首探测在窗口内返回应成功：%v", err)
		}
		<-secondCancelled
		if elapsed := time.Since(started); elapsed != 2*time.Second {
			t.Fatalf("应在首探测完成时立即返回（2s），实际 %s", elapsed)
		}
		if diagnostic.Path != "direct" || diagnostic.LatencyMillis != 88 {
			t.Fatalf("应返回慢首探测的结果：%+v", diagnostic)
		}
		if probes.Load() != 2 || created.Load() != 0 || initial.closes.Load() != 0 {
			t.Fatalf("慢首探测成功后不得重建引擎：probes=%d created=%d closes=%d", probes.Load(), created.Load(), initial.closes.Load())
		}
	})
}

func TestForwarderDiscoPingReturnsHedgedSecondProbeWhenFirstHangs(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var probes, created atomic.Int32
		firstCancelled := make(chan struct{})
		initial := &stubTunnelClient{
			disco: func(ctx context.Context) (*ipnstate.PingResult, error) {
				if probes.Add(1) == 1 {
					defer close(firstCancelled)
					<-ctx.Done()
					return nil, ctx.Err()
				}
				return &ipnstate.PingResult{
					DERPRegionID:   14,
					DERPRegionCode: "sin",
					LatencySeconds: 0.031,
				}, nil
			},
		}
		f := newSynctestForwarder(initial, func() tunnelClient {
			created.Add(1)
			return &stubTunnelClient{}
		})
		defer f.Close()

		started := time.Now()
		diagnostic, err := f.DiscoPing(t.Context())
		if err != nil {
			t.Fatalf("半程补发探测成功应保留现有引擎：%v", err)
		}
		<-firstCancelled
		if elapsed := time.Since(started); elapsed != forwarderAttemptTimeout/2 {
			t.Fatalf("半程补发成功耗时应为 %s，实际 %s", forwarderAttemptTimeout/2, elapsed)
		}
		if diagnostic.Path != "derp" || diagnostic.DERPRegionCode != "sin" || diagnostic.LatencyMillis != 31 {
			t.Fatalf("半程补发诊断结果异常：%+v", diagnostic)
		}
		if created.Load() != 0 || initial.closes.Load() != 0 {
			t.Fatalf("半程补发成功后不得重建引擎：created=%d closes=%d", created.Load(), initial.closes.Load())
		}
	})
}

func TestForwarderDiscoPingConcurrentCallersShareInPlaceRecovery(t *testing.T) {
	var created atomic.Int32
	initial := &stubTunnelClient{
		disco: func(context.Context) (*ipnstate.PingResult, error) {
			return nil, errors.New("stale derp tunnel")
		},
	}
	next := &stubTunnelClient{
		disco: func(context.Context) (*ipnstate.PingResult, error) {
			return &ipnstate.PingResult{
				PeerRelay:      "198.51.100.2:41641",
				LatencySeconds: 0.019,
			}, nil
		},
	}
	f := newStubForwarder(t, initial, func() tunnelClient {
		created.Add(1)
		return next
	})
	originalEndpoint := f.Endpoint()

	const callers = 8
	var wg sync.WaitGroup
	errs := make(chan error, callers)
	for range callers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			diag, err := f.DiscoPing(ctx)
			if err != nil {
				errs <- err
				return
			}
			if diag.Path != "peer-relay" || diag.LatencyMillis != 19 {
				errs <- errors.New("恢复后路径诊断不符合预期")
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("并发 DiscoPing 失败：%v", err)
	}
	if created.Load() != 1 || initial.closes.Load() != 1 || f.Endpoint() != originalEndpoint {
		t.Fatalf("并发 DiscoPing 应共享一次原地恢复并保持端口不变：created=%d closes=%d", created.Load(), initial.closes.Load())
	}
}
