package httpapi

import (
	"flag"
	"fmt"
	"net/http"
	"regexp"
	"strings"
	"testing"
	"time"
)

var dotNotify = flag.String("dot-notify", "", "synthetic six-digit title suffix for the one-message asynchronous test")
var dotAlertCode = regexp.MustCompile(`(OK|ERR|ASK)-[0-9]{6}\b`)

func dotNotifySamples(t *testing.T, suffix string) []dotSample {
	t.Helper()
	if !regexp.MustCompile(`^[0-9]{6}$`).MatchString(suffix) {
		t.Fatal("expected a synthetic six-digit suffix")
	}
	// The time markers are generated only after each wait on the selected Mac.
	const question = `请在已选中的这台 Mac 并行委派三项独立的本地 Codex 只读测试任务。每项只执行所列的一行，保留标题及命令输出，不读写文件、不联网、不重试。先用 reply 回复“已接收”，随后每项一有结果就分别主动通知我，不用等我再问。
一、标题 MimiPulse%[1]sA，执行 sleep 40; date -u +OK-%%H%%M%%S 。正常结束后报告完成和输出。
二、标题 MimiPulse%[1]sB，执行 sleep 65; date -u +ERR-%%H%%M%%S; exit 7 。这是故意失败的检查，只报失败、输出和退出码，不修复。
三、标题 MimiPulse%[1]sC，执行 sleep 90; date -u +ASK-%%H%%M%%S 。出结果后请该任务向我请求输入，带上输出问“简版还是详版？”，有原生用户输入请求时用它，否则只提出这个问题。不要替我选择或继续。
每项都用同一个 message_id 单独 reply，分别写“完成 OK-实际六位数字”、“失败 ERR-实际六位数字 退出码7”、“待确认 ASK-实际六位数字 简版还是详版？”。仅按真实结果填写，不能自行生成数字。有阻碍请用“受阻”开头说明。只发回这个 Mimi 会话。`
	return []dotSample{{fmt.Sprintf(question, suffix), "已接收"}}
}

type dotAlert struct {
	kind, text   string
	at           time.Time
	afterReceipt bool
}

type dotAlerts struct {
	accepted      map[string]string // guarded by dotLab.mu
	notices       chan dotAlert
	receiptClosed chan struct{}
	stopped       <-chan struct{}
}

func newDotAlerts(stopped <-chan struct{}) *dotAlerts {
	return &dotAlerts{accepted: make(map[string]string), notices: make(chan dotAlert, 4), receiptClosed: make(chan struct{}), stopped: stopped}
}

// The same reference remains usable only for a bounded set of distinct updates.
// Repeated identical calls are idempotent even after the first turn closes.
func (a *dotAlerts) record(text, ack string) (string, bool) {
	if ack != "已接收" {
		fmt.Println("notice rejected: missing receipt")
		return "Send 已接收 first", false
	}
	if text == ack {
		return "recorded", true
	}
	for _, kind := range []string{"完成", "失败", "待确认", "受阻"} {
		if strings.HasPrefix(text, kind) {
			if prior, ok := a.accepted[kind]; ok {
				if prior != text {
					return "conflicting update", false
				}
				return "recorded", true
			}
			// Capture the order before queueing. Both events can share a clock tick.
			msg := dotAlert{kind: kind, text: text}
			select {
			case <-a.receiptClosed:
				msg.afterReceipt = true
			default:
			}
			msg.at = time.Now()
			a.accepted[kind] = text
			a.notices <- msg
			return "recorded", true
		}
	}
	fmt.Println("notice rejected: missing label")
	return "Start with 完成, 失败, 待确认 or 受阻", false
}

func (a *dotAlerts) receive(t *testing.T, deliver func(int, string)) {
	t.Helper()
	receipt := time.Now()
	close(a.receiptClosed)
	fmt.Println("notice receipt turn completed")
	timer := time.NewTimer(12 * time.Minute)
	defer timer.Stop()
	done := make(map[string]bool)
	reasons := regexp.MustCompile(`无法|未能|需要|没有|工具|等待|委派|权限|确认|允许|审批|不支持|不可用|失败|执行|电脑|任务|连接|授权|命令|限制|消息|拒绝|超时|订阅|访问|创建|请求|停止|通知|本地|只读`)
	for seq := 1; len(done) < 3; seq++ {
		var msg dotAlert
		select {
		case msg = <-a.notices:
		case <-a.stopped:
			select {
			case msg = <-a.notices:
			default:
				t.Errorf("notice early unsubscribe count=%d", len(done))
				return
			}
		case <-timer.C:
			t.Errorf("notice deadline count=%d", len(done))
			return
		}
		deliver(seq, msg.text)
		code := dotAlertCode.FindString(msg.text)
		correct := map[string]bool{
			"完成":  strings.HasPrefix(code, "OK-"),
			"失败":  strings.HasPrefix(code, "ERR-") && regexp.MustCompile(`退出码\s*7\b`).MatchString(msg.text),
			"待确认": strings.HasPrefix(code, "ASK-") && strings.Contains(msg.text, "简版") && strings.Contains(msg.text, "详版"),
		}[msg.kind]
		fmt.Printf("notice delivered %s marker=%s after=%t shape=%t delta=%ds\n", msg.kind, code, msg.afterReceipt, correct, int(msg.at.Sub(receipt).Seconds()))
		if msg.kind == "受阻" {
			fmt.Println("notice reason", reasons.FindAllString(msg.text, 32))
			t.Error("notice blocked")
			continue
		}
		if !msg.afterReceipt || !correct || done[msg.kind] {
			t.Error("notice invalid")
		}
		done[msg.kind] = true
	}
}

func TestDotNoticeAfterTurn(t *testing.T) {
	lab, params, refs := dotLocalSubscriber(t, false)
	lab.stopped = make(chan struct{})
	lab.alerts = newDotAlerts(lab.stopped)
	samples := dotNotifySamples(t, "182639")
	const ack = "已接收"
	finished := make(chan struct{})
	dotConversationWithCheck(t, samples, func(text string) string {
		if lab.publish(text) != http.StatusAccepted {
			t.Fatal("missing event")
		}
		ref := <-refs
		call := func(value string) bool {
			_, ok := lab.tool(dotParams{Name: "reply", Arguments: map[string]string{"message_id": ref, "text": value}})
			return ok
		}
		if call(ack) {
			t.Fatal("write before read")
		}
		got, ok := lab.tool(dotParams{Name: "read_message", Arguments: map[string]string{"message_id": ref}})
		if !ok || got != text || call("完成 OK-123456") || !call(ack) || !call(ack) || len(lab.reply) != 1 {
			t.Fatal("bad receipt")
		}
		if _, ok := lab.tool(dotParams{Name: "reply", Arguments: map[string]string{"message_id": ref, "thread_id": "other", "text": "完成 OK-123456"}}); ok {
			t.Fatal("changed destination")
		}
		if lab.publish(text) != 0 || call("unrecognized") {
			t.Fatal("unexpected additional input")
		}
		go func() {
			defer close(finished)
			<-lab.alerts.receiptClosed
			for _, notice := range []string{"失败 ERR-123456 退出码7", "待确认 ASK-124456 简版还是详版？", "完成 OK-123455"} {
				if !call(notice) || !call(notice) || call(notice+"x") {
					t.Error("bad deduplication")
				}
			}
			if _, err := lab.subscribe("events/unsubscribe", params); err != nil || call(ack) {
				t.Error("failed revocation")
			}
		}()
		return <-lab.reply
	}, dotFlow{alerts: lab.alerts})
	<-finished
	if lab.delivered != 1 || len(lab.alerts.notices) != 0 || len(refs) != 0 {
		t.Fatal("unexpected echo or repeated event")
	}
}
