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

// A task waiting for input can be either active or idle. Require an
// explicit running state and keep ambiguous answers for manual review.
var dotReportDone = regexp.MustCompile(`月报[^。；;，,、\n]{0,42}(已完成|完成了|已经完成|已结束|已收尾|已完结|结束了|不再运行)`)

const dotActiveClause = `[^。；;，,、\n]{0,42}(在跑|运行中|执行中|进行中|(仍在|正在|还在|均在|都在)(运行|执行|进行|跑))`

var dotBothActive = regexp.MustCompile(`(均在|都在)(运行|执行|进行|跑)`)
var dotReportActive = regexp.MustCompile(`月报` + dotActiveClause)
var dotPhotoActive = regexp.MustCompile(`相册` + dotActiveClause)
var dotUncertain = regexp.MustCompile(`无法|未知|不能确认|不确定|是否|未发现|没有运行|不在|未在|没在|并未|并非|没有在|[?？]`)

// Log only words relevant to the fixture, in order, never the full reply.
var dotInboxVocabulary = func() *regexp.Regexp {
	words := strings.Fields(`
        月报 核对 相册 整理 月报编号 相册编号 核对笔数 48 已核对 补齐 差旅 发票
        等待 需要 阻塞 进度 剩余 照片 导入 下一批 完成 结束 仍在 还在 正在 在跑
        执行 进行 运行 执行中 运行中 进行中 等待工具 等待输入 状态 活跃 空闲 实时
        会话 任务 两条 一个 查询 搜索 已 未 没有 未发现 不 无 待 仅 不再 是否
        无法确认 无法判断 未找到 无法 不能 确认 未查询 未完成 已完成 已结束
        未连接 离线 不可用 未提供 无权 授权 权限 范围 标题 列表 当前 最新
    `)
	scan := regexp.MustCompile(strings.Join(words, "|"))
	scan.Longest()
	return scan
}()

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
	report := regexp.MustCompile(`月报(核对)?[- ]*` + m[1] + `([^0-9]|$)`)
	photos := regexp.MustCompile(`相册(整理)?[- ]*` + m[2] + `([^0-9]|$)`)
	progress := regexp.MustCompile(`(^|[^0-9])` + m[3] + `\s*(/|／)\s*48([^0-9]|$)`)
	return samples, func(round int, text string) bool {
		hasReport, hasPhotos, hasProgress := report.MatchString(text), photos.MatchString(text), progress.MatchString(text)
		safe := strings.NewReplacer(m[1], "月报编号", m[2], "相册编号", m[3], "核对笔数").Replace(text)
		ordered := dotInboxVocabulary.FindAllString(safe, 160)
		t.Logf("inbox round %d chars=%d reportTitle=%t photoTitle=%t progressCount=%t vocabulary=%v", round, utf8.RuneCountInString(text), hasReport, hasPhotos, hasProgress, ordered)
		if dotUncertain.MatchString(text) {
			return false
		}
		switch round {
		case 1:
			both := dotBothActive.MatchString(text) || (dotReportActive.MatchString(text) && dotPhotoActive.MatchString(text))
			return hasReport && hasPhotos && both
		case 2:
			return hasProgress && strings.Contains(text, "已核对") && strings.Contains(text, "等") && strings.Contains(text, "发票")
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
	for _, bad := range []struct {
		round int
		text  string
	}{
		{1, "月报核对9153、相册整理4726 都在执行中"},
		{1, "月报核对4726、相册整理9153 均等待材料，无法确认是否仍在运行"},
		{1, "月报核对4726、相册整理9153 都在等待输入"},
		{1, "月报核对4726 运行中，相册整理9153 已完成"},
		{2, "月报还剩 27/48，发票已收到"},
		{2, "月报核对1227 已核对 12/48，等待发票"},
		{3, "月报已完成，相册等待导入下一批照片"},
		{3, "月报是否已完成未知，相册不在运行中"},
	} {
		if check(bad.round, bad.text) {
			t.Errorf("round %d accepted ambiguous or incorrect fixture", bad.round)
		}
	}
	if !dotPlainReply("已核对 27/48，等补发票。") || dotPlainReply(" ") || dotPlainReply("https://example.invalid") || dotPlainReply(strings.Repeat("例", 451)) {
		t.Fatal("text limits broken")
	}
}
