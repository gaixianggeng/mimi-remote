package pushbridge

import (
	"context"
	"errors"
	"testing"
	"time"
)

func TestLiveActivityStaleStartFailureDoesNotBackoffOrSpendReplacementBudget(t *testing.T) {
	h := newLAHarness(t, "device-1")
	var queued []func(context.Context)
	h.engine.dispatch = func(delivery func(context.Context)) { queued = append(queued, delivery) }
	h.respond = func(n LiveActivityNotification) error {
		if n.Ticket == "start-old" {
			return errors.New("transient failure")
		}
		return nil
	}

	h.register("device-1", ActivityTicketStart, "start-old", "")
	h.engine.TurnStarted("codex", "thread-1", "turn-1")
	h.clock.advance(liveActivityStartGrace + time.Second)
	if len(queued) != 1 {
		t.Fatalf("首张 start 票据应触发一次投递，got %d", len(queued))
	}

	// 旧 start 投递在途期间，设备轮换登记了新的 start 票据。
	h.register("device-1", ActivityTicketStart, "start-new", "")

	// 旧 start 票据回报失败：应立即放行新 start 票据，既不写入退避也不消耗新票据的重试预算。
	queued[0](context.Background())
	if len(queued) != 2 {
		t.Fatalf("旧 start 失败后新 start 票据应立即投递而不受退避阻塞，got %d", len(queued))
	}
	queued[1](context.Background())
	if n := h.last(); n.Ticket != "start-new" || n.Event != LiveActivityEventStart {
		t.Fatalf("期望新 start 票据成功投递，got %+v", n)
	}
}

func TestLiveActivityStartAttemptsResetAcrossActivePeriods(t *testing.T) {
	h := newLAHarness(t, "device-1")
	var queued []func(context.Context)
	h.engine.dispatch = func(delivery func(context.Context)) { queued = append(queued, delivery) }
	h.respond = func(n LiveActivityNotification) error {
		return errors.New("temporary provider outage")
	}

	h.register("device-1", ActivityTicketStart, "start-1", "")

	// 第一轮活跃期：连续失败 2 次（未达上限 3），随后会话结束进入空闲。
	h.engine.TurnStarted("codex", "thread-1", "turn-1")
	h.clock.advance(liveActivityStartGrace + time.Second)
	if len(queued) != 1 {
		t.Fatalf("period 1 attempt 1 not queued, got %d", len(queued))
	}
	queued[0](context.Background())
	h.clock.advance(liveActivityMinInterval + time.Second)
	if len(queued) != 2 {
		t.Fatalf("period 1 attempt 2 not queued, got %d", len(queued))
	}
	queued[1](context.Background())
	h.engine.TurnEnded("codex", "thread-1", "turn-1", "completed")

	// 退避过后开启第二轮活跃期：应拥有完整 3 次重试预算，而不是沿用第一轮的 2 次失败导致 1 次就放弃。
	h.clock.advance(liveActivityMaxBackoff + time.Second)
	h.engine.TurnStarted("codex", "thread-1", "turn-2")
	h.clock.advance(liveActivityStartGrace + time.Second)

	for attempt := 1; attempt <= liveActivityMaxStartAttempts; attempt++ {
		if len(queued) < 2+attempt {
			t.Fatalf("period 2 应至少拥有 %d 次完整尝试，当前总投递=%d", attempt, len(queued))
		}
		queued[2+attempt-1](context.Background())
		h.clock.advance(liveActivityMaxBackoff + time.Second)
	}
	if len(queued) != 2+liveActivityMaxStartAttempts {
		t.Fatalf("period 2 满 %d 次失败后应停止重试，实际总投递=%d", liveActivityMaxStartAttempts, len(queued))
	}
}

func TestLiveActivityStaleStartSuccessPreventsDuplicateStartOnReplacementTicket(t *testing.T) {
	h := newLAHarness(t, "device-1")
	var queued []func(context.Context)
	h.engine.dispatch = func(delivery func(context.Context)) { queued = append(queued, delivery) }

	h.register("device-1", ActivityTicketStart, "start-old", "")
	h.engine.TurnStarted("codex", "thread-1", "turn-1")
	h.clock.advance(liveActivityStartGrace + time.Second)
	if len(queued) != 1 {
		t.Fatalf("首张 start 票据应触发一次投递，got %d", len(queued))
	}

	// 旧 start 投递在途期间，设备轮换登记了新的 start 票据。
	h.register("device-1", ActivityTicketStart, "start-new", "")

	// 旧 start 票据成功返回：本轮活跃期已由旧票据拉起，绝不能立刻再用新票据对同一活跃期重复 push-to-start。
	queued[0](context.Background())
	if len(queued) != 1 {
		t.Fatalf("旧 start 成功后同一活跃期不应再用新票据重复 start，实际总投递=%d", len(queued))
	}
	if n := h.last(); n.Ticket != "start-old" || n.Event != LiveActivityEventStart {
		t.Fatalf("期望已送达的是旧 start 票据，got %+v", n)
	}

	// 下一轮新活跃期仍应使用新 start 票据正常拉起。
	h.engine.TurnEnded("codex", "thread-1", "turn-1", "completed")
	h.clock.advance(time.Second)
	h.engine.TurnStarted("codex", "thread-1", "turn-2")
	h.clock.advance(liveActivityStartGrace + time.Second)
	if len(queued) != 2 {
		t.Fatalf("下一轮活跃期应使用新 start 票据发起投递，实际总投递=%d", len(queued))
	}
	queued[1](context.Background())
	if n := h.last(); n.Ticket != "start-new" || n.Event != LiveActivityEventStart {
		t.Fatalf("期望下一轮使用新 start 票据成功投递，got %+v", n)
	}
}
