package httpapi

import (
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
)

func TestDeepSeekRejectedDuplicateKeepsAcceptedPromptObservation(t *testing.T) {
	fixture := newTurnPushFixture(t, true)
	registerPushDeviceWithFields(t, fixture.server, "device-new", map[string]any{"supports_deepseek_messages": true})

	finishFirst := fixture.router.beginHarnessTurnPush(turnPushSession, "same-request")
	finishFirst(true)
	follow := fixture.harness.waitFollow(t)
	finishDuplicate := fixture.router.beginHarnessTurnPush(turnPushSession, "same-request")
	finishDuplicate(false)

	if fixture.watcherCount() != 1 {
		t.Fatal("明确拒绝的重复提交撤掉了先前已接受提交的观察")
	}
	follow.send(t, turnPushUserMessage(1, "same-request"))
	follow.send(t, turnPushTurnEnd(2, 1, "completed"))
	fixture.provider.waitFor(t, pushbridge.EventTurnCompleted)
	follow.waitClosed(t)
}

func TestDeepSeekRejectedAttemptKeepsUnfinishedSiblingObservation(t *testing.T) {
	fixture := newTurnPushFixture(t, true)
	registerPushDeviceWithFields(t, fixture.server, "device-new", map[string]any{"supports_deepseek_messages": true})

	finishFirst := fixture.router.beginHarnessTurnPush(turnPushSession, "same-request")
	finishDuplicate := fixture.router.beginHarnessTurnPush(turnPushSession, "same-request")
	follow := fixture.harness.waitFollow(t)
	finishFirst(false)
	if fixture.watcherCount() != 1 {
		t.Fatal("拒绝一次提交时还有结果未知的同一请求不能撤掉观察")
	}
	finishDuplicate(false)
	if fixture.watcherCount() != 0 {
		t.Fatal("同一请求的所有尝试已明确拒绝，应归还观察名额")
	}
	follow.waitClosed(t)
}

func TestDeepSeekTurnEndWithoutIdentityClearsNotificationArm(t *testing.T) {
	watcher := &harnessTurnPushWatcher{
		sessionID: turnPushSession,
		pending:   map[string]*harnessTurnPushSubmission{"queued": {}},
		armed:     true,
	}
	watchers := harnessTurnPushWatchers{watchers: map[string]*harnessTurnPushWatcher{turnPushSession: watcher}}
	parse := func(raw string) harnessTurnPushRecord {
		t.Helper()
		record, ok := decodeHarnessTurnPushRecord([]byte(raw))
		if !ok {
			t.Fatalf("无效夹具：%s", raw)
		}
		return record
	}
	if _, deliver, done := watchers.observe(watcher, parse(`{"type":"event","event":{"type":"turn/end","data":{"reason":{"kind":"completed"}}}}`)); deliver || done {
		t.Fatal("缺少身份的回合不能提醒，且仍需观察后续提交")
	}
	if _, deliver, _ := watchers.observe(watcher, parse(`{"type":"event","event":{"type":"turn/end","seq":10,"data":{"turn":2}}}`)); deliver {
		t.Fatal("不含 Mimi 提交的后续回合不应继承先前提醒")
	}
	watchers.observe(watcher, parse(`{"type":"event","event":{"type":"user/message","data":{"source":{"rpcId":"queued"}}}}`))
	if _, deliver, done := watchers.observe(watcher, parse(`{"type":"event","event":{"type":"turn/end","seq":15,"data":{"turn":3}}}`)); !deliver || !done {
		t.Fatal("后续真实的 Mimi 提交仍应收到一次完成提醒")
	}
}

func TestDeepSeekOnlyAcceptedFollowUpMakesResultIntermediate(t *testing.T) {
	record, ok := decodeHarnessTurnPushRecord([]byte(`{"type":"event","event":{"type":"turn/end","seq":15,"data":{"turn":3}}}`))
	if !ok {
		t.Fatal("无效的结束事件")
	}
	for _, accepted := range []bool{true, false} {
		watcher := &harnessTurnPushWatcher{
			sessionID: turnPushSession,
			pending:   map[string]*harnessTurnPushSubmission{"next": {mayBeAccepted: accepted}},
			armed:     true,
		}
		watchers := harnessTurnPushWatchers{watchers: map[string]*harnessTurnPushWatcher{turnPushSession: watcher}}
		message, deliver, done := watchers.observe(watcher, record)
		if !deliver || done || message.Intermediate != accepted {
			t.Fatalf("后续提交已接受=%t，错误的结束提醒状态 intermediate=%t deliver=%t done=%t", accepted, message.Intermediate, deliver, done)
		}
	}
}
