package pushbridge

import (
	"context"
	"slices"
	"testing"
)

func TestActionDeviceRevocationDoesNotMutateReturnedSnapshot(t *testing.T) {
	s := NewActionStore(0)
	issued, _, err := s.Issue(Action{Runtime: "codex", SessionKey: "session", RequestID: "request"}, []string{"device-a", "device-b"})
	if err != nil {
		t.Fatal(err)
	}
	snapshot, _ := s.Get(issued.ID)
	s.RevokeDevice("device-a")

	if !slices.Equal(snapshot.DeviceIDs, []string{"device-a", "device-b"}) {
		t.Fatalf("返回的动作快照被后续注销改写：%v", snapshot.DeviceIDs)
	}
	current, _ := s.Get(issued.ID)
	if !slices.Equal(current.DeviceIDs, []string{"device-b"}) {
		t.Fatalf("当前登记的设备集合不正确：%v", current.DeviceIDs)
	}
}

func TestDecisionReportsRevokedWhenResolutionWinsBeforeLocalSettle(t *testing.T) {
	manager, _ := newTestManager(t, true, "device-a")
	t.Cleanup(manager.Close)
	action, _, created := manager.PreparePending(codexApproval())
	if !created {
		t.Fatal("未签发待审批动作")
	}
	var calls int
	resolve := func(context.Context, Action, Decision) error {
		calls++
		// 写入连接的返回不是上游接受哪个决定的证据。另一条 resolved
		// 先撤销动作时，不能把本次本地写入报告为用户的决定已获接受。
		manager.PrepareResolve(action.Runtime, action.SessionKey, action.RequestID)
		return nil
	}

	got, outcome, err := manager.Decide(t.Context(), action.ID, "device-a", DecisionAllow, resolve)
	if err != nil || outcome != OutcomeGone || got.State != StateRevoked {
		t.Fatalf("先撤销的动作不应报告决定成功：state=%v outcome=%v err=%v", got.State, outcome, err)
	}
	_, outcome, err = manager.Decide(t.Context(), action.ID, "device-a", DecisionAllow, resolve)
	if err != nil || outcome != OutcomeGone || calls != 1 {
		t.Fatalf("重复请求应保持作废且不转发：outcome=%v calls=%d err=%v", outcome, calls, err)
	}
}
