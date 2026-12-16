package pushbridge

import (
	"context"
	"sync"
	"testing"
	"time"
)

func TestPreparePendingSkipsFanoutAfterActionAlreadyResolved(t *testing.T) {
	manager, _ := newTestManager(t, true, "device-a")
	var mu sync.Mutex
	var events []string
	manager.notifyer = func(_ context.Context, n Notification) error {
		mu.Lock()
		events = append(events, n.Event)
		mu.Unlock()
		return nil
	}

	_, pendingDelivery, created := manager.PreparePending(codexApproval())
	if !created || pendingDelivery == nil {
		t.Fatal("应签发新的待审批动作与投递闭包")
	}
	req := codexApproval()
	resolveDelivery := manager.PrepareResolve(req.Runtime, req.SessionKey, req.RequestID)
	if resolveDelivery == nil {
		t.Fatal("撤销刚签发的待审批动作应返回 resolved 投递闭包")
	}

	// resolved 先投递，迟到的 pending 闭包随后才执行：绝不能在 resolved 之后发出滞后 pending。
	resolveDelivery(t.Context())
	pendingDelivery(t.Context())

	mu.Lock()
	defer mu.Unlock()
	if len(events) != 1 || events[0] != EventApprovalResolved {
		t.Fatalf("已终结动作不得补发迟到 pending，实际事件序列：%v", events)
	}
}

func TestResolveWaitsForInFlightPendingApprovalDelivery(t *testing.T) {
	manager, _ := newTestManager(t, true, "device-a")
	pendingStarted := make(chan struct{})
	releasePending := make(chan struct{})
	var mu sync.Mutex
	var events []string
	manager.notifyer = func(_ context.Context, n Notification) error {
		if n.Event == EventApprovalPending {
			close(pendingStarted)
			<-releasePending
		}
		mu.Lock()
		events = append(events, n.Event)
		mu.Unlock()
		return nil
	}

	req := codexApproval()
	action, pendingDelivery, created := manager.PreparePending(req)
	if !created || pendingDelivery == nil {
		t.Fatal("应签发新的待审批动作")
	}

	pendingDone := make(chan struct{})
	go func() {
		pendingDelivery(t.Context())
		close(pendingDone)
	}()
	<-pendingStarted

	resolveDelivery := manager.PrepareResolve(req.Runtime, req.SessionKey, req.RequestID)
	if resolveDelivery == nil {
		t.Fatal("应返回 resolved 投递闭包")
	}
	resolveDone := make(chan struct{})
	go func() {
		resolveDelivery(t.Context())
		close(resolveDone)
	}()

	// 等到 resolve goroutine 真正进入 waitPendingApprovalDelivery 登记并阻塞，避免靠调度碰巧通过。
	deadline := time.Now().Add(time.Second)
	for {
		manager.approvalDeliveryMu.Lock()
		_, waiting := manager.resolvedDispatched[action.ID]
		manager.approvalDeliveryMu.Unlock()
		if waiting {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("等待 resolve 进入排队状态超时")
		}
		time.Sleep(time.Millisecond)
	}

	// pending 仍在途时，resolved 必须等待它完成再发往 Provider。
	select {
	case <-resolveDone:
		t.Fatal("resolved 在 pending 尚未完成时抢先返回")
	default:
	}
	mu.Lock()
	deliveredWhilePendingInFlight := len(events)
	mu.Unlock()
	if deliveredWhilePendingInFlight != 0 {
		t.Fatalf("pending 尚未完成时不应提前投递 resolved，实际：%d", deliveredWhilePendingInFlight)
	}

	close(releasePending)
	<-pendingDone
	<-resolveDone

	mu.Lock()
	defer mu.Unlock()
	if len(events) != 2 || events[0] != EventApprovalPending || events[1] != EventApprovalResolved {
		t.Fatalf("投递顺序必须是 pending 在前、resolved 在后，实际：%v", events)
	}
}

func TestResolveCanceledWhileWaitingDoesNotSendResolvedBeforePending(t *testing.T) {
	manager, _ := newTestManager(t, true, "device-a")
	pendingStarted := make(chan struct{})
	releasePending := make(chan struct{})
	var mu sync.Mutex
	var events []string
	manager.notifyer = func(_ context.Context, n Notification) error {
		if n.Event == EventApprovalPending {
			close(pendingStarted)
			<-releasePending
		}
		mu.Lock()
		events = append(events, n.Event)
		mu.Unlock()
		return nil
	}

	req := codexApproval()
	_, pendingDelivery, created := manager.PreparePending(req)
	if !created || pendingDelivery == nil {
		t.Fatal("应签发新的待审批动作")
	}

	pendingDone := make(chan struct{})
	go func() {
		pendingDelivery(t.Context())
		close(pendingDone)
	}()
	<-pendingStarted

	resolveDelivery := manager.PrepareResolve(req.Runtime, req.SessionKey, req.RequestID)
	if resolveDelivery == nil {
		t.Fatal("应返回 resolved 投递闭包")
	}
	resolveCtx, cancelResolve := context.WithCancel(t.Context())
	resolveDone := make(chan struct{})
	go func() {
		resolveDelivery(resolveCtx)
		close(resolveDone)
	}()
	cancelResolve()
	<-resolveDone

	close(releasePending)
	<-pendingDone

	mu.Lock()
	defer mu.Unlock()
	if len(events) != 1 || events[0] != EventApprovalPending {
		t.Fatalf("等待期间被取消的 resolved 不应在 pending 完成前发出，实际：%v", events)
	}
}
