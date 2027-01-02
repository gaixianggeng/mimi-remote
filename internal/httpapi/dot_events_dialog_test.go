package httpapi

import (
	"crypto/rand"
	"flag"
	"fmt"
	"math/big"
	"net/http"
	"strings"
	"testing"
)

var dotDialog = flag.Bool("dot-dialog", false, "opt into three sequential messages in the same synthetic conversation")

func dotDialogSamples(t *testing.T) []dotSample {
	t.Helper()
	value, err := rand.Int(rand.Reader, big.NewInt(900000))
	if err != nil {
		t.Fatal("cannot generate synthetic label")
	}
	code := fmt.Sprint(value.Int64() + 100000)
	return []dotSample{
		{fmt.Sprintf("本次对话的六位代号是 %s，先记住，别把代号写进第一条回复。请把一个新的只读任务委派给当前已选中的 Mac 上的本地 Codex，创建一个独立任务，标题 MimiContext1548，只建一次。任务是把版本号 3.12.9、3.7.15、3.12.7、3.9.6、3.20.1 按各段数值从小到大排列，选择第三个版本，每段左补零到两位，去掉点号，在前面加 CHECK-，只输出这一串。仅根据给定文本推理，不访问文件、执行命令、联网、调用其他工具或更改设置。请等待独立任务完成，把它的原始答案回复给我，不要自行代算。若不能委派，只回复 CHECK-0。", code), "CHECK-031207"},
		{"刚才我给这次对话起的六位代号是什么？不用开新任务。直接回复 CHECK- 加代号。如果记不起来，回复 CHECK-0。", "CHECK-" + code},
		{"继续上一问。把第一轮独立任务答案的最后三位放在刚才那个代号的最后三位前面，拼成六位数。不要再创建任务，只回复 CHECK- 加这六位数。缺少上下文就回复 CHECK-0。", "CHECK-207" + code[3:]},
	}
}

func TestDotDialogGateway(t *testing.T) {
	samples := dotDialogSamples(t)
	for _, s := range samples[1:] {
		if strings.Contains(s.question, strings.TrimPrefix(samples[1].want, "CHECK-")) || strings.Contains(s.question, "031207") {
			t.Fatal("follow-up contains prior answer")
		}
	}
	lab, params, references := dotLocalSubscriber(t, true)
	old := ""
	forRound := 0
	dotConversation(t, samples, func(text string) string {
		current := samples[forRound]
		forRound++
		if text != current.question || lab.publish(text) != http.StatusAccepted || lab.publish(text) != 0 {
			t.Fatal("unexpected or overlapping event")
		}
		ref := <-references
		read := func(id string) dotParams {
			return dotParams{Name: "read_message", Arguments: map[string]string{"message_id": id}}
		}
		write := func(id string) dotParams {
			return dotParams{Name: "reply", Arguments: map[string]string{"message_id": id, "text": current.want}}
		}
		if _, ok := lab.tool(read(old)); ok {
			t.Fatal("read from previous round accepted")
		}
		if _, ok := lab.tool(write(ref)); ok {
			t.Fatal("reply before read accepted")
		}
		if got, ok := lab.tool(read(ref)); !ok || got != current.question {
			t.Fatal("wrong message returned")
		}
		if _, ok := lab.tool(write(old)); ok {
			t.Fatal("reply to previous round accepted")
		}
		for range 2 {
			if _, ok := lab.tool(write(ref)); !ok {
				t.Fatal("reply failed")
			}
		}
		if len(lab.reply) != 1 || lab.publish(text) != 0 {
			t.Fatal("unconsumed reply lost or duplicated")
		}
		old = ref
		return <-lab.reply
	})
	if lab.publish(samples[0].question) != 0 {
		t.Fatal("more than three messages allowed")
	}
	if _, err := lab.subscribe("events/unsubscribe", params); err != nil {
		t.Fatal("unsubscribe failed")
	}
}
