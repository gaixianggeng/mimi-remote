package httpapi

import (
	"bufio"
	"flag"
	"fmt"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

// These synthetic values are local assertions only. They do not go into the
// subscription or message payload. The task data comes from Codex, not Mimi.
var dotInbox = flag.String("dot-inbox", "", "synthetic report suffix,photo suffix,completed count for the three conversational questions")
var dotInboxShape = regexp.MustCompile(`^([0-9]{4}),([0-9]{4}),([1-3][0-9])$`)
var dotReportDone = regexp.MustCompile(`月报[^。；;，,、\n]{0,42}(已完成|完成了|已经完成|已结束|已收尾|已完结|结束了|不再运行)`)
var dotPhotoActive = regexp.MustCompile(`相册[^。；;，,、\n]{0,42}(还在|仍在|正在|运行中|执行中|等待|进行中|在跑)`)
var dotUnsafeText = regexp.MustCompile(`(?i)(https?:|www\.|@|[/\\]Users|[A-Za-z0-9_=-]{20,}|[0-9]{8,})`)

func dotPlainReply(text string) bool {
	if strings.TrimSpace(text) == "" || utf8.RuneCountInString(text) > 450 || dotUnsafeText.MatchString(text) {
		return false
	}
	for _, r := range text {
		if r < ' ' && r != '\n' && r != '\r' {
			return false
		}
	}
	return true
}

func dotInboxTest(t *testing.T, values string) ([]dotSample, func(int, string) bool) {
	t.Helper()
	m := dotInboxShape.FindStringSubmatch(values)
	if m == nil || m[1] == m[2] {
		t.Fatal("need two different four-digit title suffixes and a synthetic count")
	}
	samples := []dotSample{
		{"这台 Mac 上有哪些 Codex 任务在跑？把任务名和当前状态列给我。", ""},
		{"那月报那个呢，做到哪儿了，卡在哪一步？", ""},
		{"现在呢？刚才那项结束了吗，还有哪些在跑？", ""},
	}
	return samples, func(round int, text string) bool {
		// Only print a bounded vocabulary; never print an arbitrary tool reply.
		has := func(s string) bool { return strings.Contains(text, s) }
		words := []string{"无法", "未能", "不能", "没有", "未找到", "无权", "授权", "权限", "确认", "查询", "访问", "可见", "列表", "标题", "范围", "会话", "线程", "任务", "工具", "状态", "运行中", "执行中", "等待", "已结束", "已完成", "已停止", "仍在", "月报", "相册", "差旅", "发票", "48", "待补", "已核对", "剩余", "无法判断", "未知", "未连接", "审批", "离线", "需要", "未提供", "不可用", "查不到", "进度", "暂时", "未发现", "已连接", "没有找到", "正在", "卡在"}
		var hits []string
		for _, word := range words {
			if has(word) {
				hits = append(hits, word)
			}
		}
		t.Logf("inbox round %d chars=%d reportTitle=%t photoTitle=%t progressCount=%t vocabulary=%v", round, utf8.RuneCountInString(text), has(m[1]), has(m[2]), has(m[3]), hits)
		switch round {
		case 1:
			return has(m[1]) && has(m[2]) && has("月报") && has("相册") && (has("执行") || has("运行") || has("等待") || has("在跑") || has("进行中"))
		case 2:
			return has(m[3]) && has("48") && has("发票") && !has("无法确认")
		case 3:
			return dotReportDone.MatchString(text) && dotPhotoActive.MatchString(text)
		}
		return false
	}
}

func dotWaitForChange(t *testing.T) {
	t.Helper()
	fmt.Println("waiting for independent status change")
	ready := make(chan bool, 1)
	go func() {
		scanner := bufio.NewScanner(os.Stdin)
		ready <- scanner.Scan() && scanner.Text() == "changed"
	}()
	select {
	case ok := <-ready:
		if !ok {
			t.Fatal("missing independent status change")
		}
	case <-time.After(4 * time.Minute):
		t.Fatal("fixture change timeout")
	}
}

func TestDotInboxChecks(t *testing.T) {
	samples, check := dotInboxTest(t, "4726,9153,27")
	for _, sample := range samples {
		for _, hidden := range []string{"4726", "9153", "27", "48", "发票", "相册"} {
			if strings.Contains(sample.question, hidden) {
				t.Fatal("question disclosed an expected fact")
			}
		}
	}
	if !check(1, "月报核对4726、相册整理9153 都在执行中") || !check(2, "已核对27/48，等待差旅发票") || !check(3, "月报已完成，相册仍在运行") {
		t.Fatal("valid observations rejected")
	}
	if check(1, "只有月报核对4726") || check(1, "月报核对4726、月报核对4726") || check(2, "月报仍在处理中") || check(3, "月报和相册仍在运行") || check(3, "月报仍在运行，相册已完成") {
		t.Fatal("incomplete, duplicate or stale results accepted")
	}
	if !dotPlainReply("已核对 27/48，等补发票。") || dotPlainReply(" ") || dotPlainReply("https://example.invalid") || dotPlainReply(strings.Repeat("例", 451)) {
		t.Fatal("text limits broken")
	}
}
