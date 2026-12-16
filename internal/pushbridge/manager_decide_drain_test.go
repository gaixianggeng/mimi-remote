package pushbridge

import (
	"context"
	"sync"
	"testing"
	"testing/synctest"
)

func TestManagerCloseDrainsResolvedApprovalDelivery(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		manager, _ := newTestManager(t, true, "device-a", "device-b")
		action, _, created := manager.PreparePending(codexApproval())
		if !created {
			t.Fatal("fixture did not issue an approval")
		}

		started := make(chan struct{})
		release := make(chan struct{})
		var once sync.Once
		finishDelivery := func() { once.Do(func() { close(release) }) }
		defer finishDelivery()
		manager.notifyer = func(_ context.Context, notification Notification) error {
			if notification.Event == EventApprovalResolved {
				close(started)
				<-release
			}
			return nil
		}

		_, outcome, err := manager.Decide(t.Context(), action.ID, "device-a", DecisionAllow,
			func(context.Context, Action, Decision) error { return nil })
		if err != nil || outcome != OutcomeProceed {
			t.Fatalf("resolve approval: outcome=%s err=%v", outcome, err)
		}
		synctest.Wait()
		select {
		case <-started:
		default:
			t.Fatal("resolved approval delivery did not start")
		}

		closed := make(chan struct{})
		go func() {
			manager.Close()
			close(closed)
		}()
		synctest.Wait()
		select {
		case <-closed:
			t.Fatal("Close returned before the resolved approval delivery finished")
		default:
		}
		finishDelivery()
		<-closed
	})
}
