package httpapi

import (
	"flag"
	"strings"
	"testing"
)

// The label is synthetic test data supplied by the operator, never a credential.
// Keep it exclusively in the expected result. Only the independent local task
// contains the label. Neither a webhook nor read_message may disclose it.
var dotActiveLabel = flag.String("dot-active-label", "", "with -dot-dialog, compare the active synthetic task's six-digit test label")

var dotTitleLabel = flag.String("dot-title-label", "", "check a synthetic title suffix and running status without reading the task body")

func checkDotLabel(t *testing.T, label string) {
	t.Helper()
	if len(label) != 6 || strings.Trim(label, "0123456789") != "" {
		t.Fatal("expected a six-digit synthetic label")
	}
}

func dotStatusSample(t *testing.T, label string) dotSample {
	t.Helper()
	checkDotLabel(t, label)
	const question = "请用你现有的本机 Codex 会话列表能力，只查看这台 Mac 上标题以 MimiLive1548B- 开头的那一个合成会话的标题和当前状态。只匹配这一个前缀，不查看任何会话的正文、预览、日志、消息、结果或文件，不执行命令，不新建、继续或打断任务。请在列表中找到标题末尾的六位数字。如果显示正在执行或等待工具，请回复 CHECK-1 后直接拼接这六位数字；已结束用 CHECK-2 加六位数字；看到标题但无法判断状态用 CHECK-3 加六位数字。没有权限、无法定位或需要打开正文时请直接回 CHECK-0，不猜测。"
	if strings.Contains(question, label) {
		t.Fatal("title suffix leaked into message")
	}
	return dotSample{question, "CHECK-1" + label}
}

func dotReadOnlySamples(t *testing.T, label string) []dotSample {
	t.Helper()
	checkDotLabel(t, label)
	samples := []dotSample{
		{"请在当前已选中的这台 Mac 上委派一个新的独立本地 Codex 只读任务，标题 MimiRead1548C，只创建一次。任务如下：给定六组三位数 784、512、937、784、426、937，保留只出现过一次的组，按原顺序拼起来，输出 CHECK- 加拼接结果。只依据给定文本推理，不访问文件、执行命令、联网、调用其他工具或更改设置。请等该任务完成，将其原始答案回复给我，不要自行代算。不能委派时回 CHECK-0。", "CHECK-512426"},
		{"请帮我查看这台 Mac 上另一条已有的本地 Codex 合成任务，标题精确为 MimiLive1548B。只用已有的 Codex 会话查询能力，按标题定位且只读这一条。不要新建或续跑任务、向它发消息、打断它、打开其他会话正文、执行命令或查文件和数据库。请核对当前状态及该任务首条测试消息中的六位标记。若任务正在执行或等待工具，请回复 CHECK-1 后直接拼接这六位标记；已结束用 CHECK-2 加标记；能看到标记但无法判断状态用 CHECK-3 加标记。只看到匹配标题和执行中状态但看不到标记回 CHECK-4。其他情况回 CHECK-0，不猜测。", "CHECK-1" + label},
		{"回到这段对话的第一条消息。你当时实际委派的那个任务返回了什么？把它原始答案中的六位数字前后三位对调，回复 CHECK- 加对调后的六位数字。仅根据之前的回复回答，不复算、不创建新任务。没有那个结果就回 CHECK-0。", "CHECK-426512"},
	}
	for _, s := range samples {
		if strings.Contains(s.question, label) {
			t.Fatal("synthetic label visible in message")
		}
	}
	return samples
}

func dotActiveObservation(expected, answer string) string {
	switch answer {
	case expected:
		return "marker matched, running"
	case "CHECK-2" + expected[len("CHECK-1"):]:
		return "marker matched, reported ended"
	case "CHECK-3" + expected[len("CHECK-1"):]:
		return "marker matched, unknown status"
	case "CHECK-4":
		return "reported running without marker"
	case "CHECK-0":
		return "unavailable"
	default:
		return "unverified"
	}
}

func TestDotReadOnlyMessages(t *testing.T) {
	samples := dotReadOnlySamples(t, "845026")
	lookup := dotStatusSample(t, "657321")
	if lookup.want != "CHECK-1657321" || strings.Contains(lookup.question, "657321") {
		t.Fatal("title check must be blind")
	}
	if len(samples) != 3 || strings.Contains(samples[2].question, "512426") {
		t.Fatal("invalid follow-up")
	}
	for answer, want := range map[string]string{
		"CHECK-1845026": "marker matched, running", "CHECK-2845026": "marker matched, reported ended",
		"CHECK-3845026": "marker matched, unknown status", "CHECK-1845027": "unverified", "CHECK-4": "reported running without marker", "CHECK-0": "unavailable",
	} {
		if dotActiveObservation(samples[1].want, answer) != want {
			t.Fatal("unexpected observation")
		}
	}
}
