//go:build linux

package main

import (
	"fmt"
	"io"
	"os"
	"regexp"
	"strings"
	"time"
	"unicode"

	qrcode "github.com/skip2/go-qrcode"
)

var terminalEscape = regexp.MustCompile("\x1b(?:\\[[0-?]*[ -/]*[@-~]|\\][^\x07\x1b]*(?:\x07|\x1b\\\\))")

func safeLinuxTerminalText(value string) string {
	value = terminalEscape.ReplaceAllString(value, "")
	value = strings.Map(func(r rune) rune {
		if r == '\n' || r == '\t' {
			return r
		}
		if unicode.IsControl(r) || unicode.In(r, unicode.Cf) {
			return -1
		}
		return r
	}, value)
	return redactTrayText(value)
}

func terminalCellWidth(r rune) int {
	if unicode.Is(unicode.Mn, r) {
		return 0
	}
	if unicode.In(r, unicode.Han, unicode.Hangul, unicode.Hiragana, unicode.Katakana) || r >= 0xff01 && r <= 0xff60 || r >= 0x3000 && r <= 0x303f || r >= 0x1f300 && r <= 0x1faff {
		return 2
	}
	return 1
}

func terminalClip(line string, width int) string {
	var out strings.Builder
	used := 0
	for _, r := range strings.ReplaceAll(line, "\t", "  ") {
		used += terminalCellWidth(r)
		if used > width {
			break
		}
		out.WriteRune(r)
	}
	return out.String()
}

// 先对整行脱敏，再按终端列宽折行，避免窄窗口截断确认警告或拆开敏感内容。
func wrappedTerminalLines(text string, width int) []string {
	var lines []string
	for _, line := range strings.Split(strings.ReplaceAll(text, "\t", "  "), "\n") {
		start, used, split := 0, 0, -1
		for i, r := range line {
			cells := terminalCellWidth(r)
			if used+cells > width && i > start {
				if split > start {
					lines = append(lines, line[start:split])
					start = split + 1
					used = 0
					for _, part := range line[start:i] {
						used += terminalCellWidth(part)
					}
				} else {
					lines = append(lines, line[start:i])
					start, used = i, 0
				}
				split = -1
			}
			if r == ' ' && i > start {
				split = i
			}
			used += cells
		}
		lines = append(lines, line[start:])
	}
	return lines
}

func (s *linuxTerminalScreen) draw(w io.Writer, width, height int, now time.Time) {
	s.expire(now)
	fmt.Fprint(w, "\x1b[H\x1b[2J")
	if width < 45 || height < 15 {
		fmt.Fprint(w, linuxText("Mimi Remote\n请放大终端至至少 45 列 × 15 行。\nq + Enter 退出\n> ", "Mimi Remote\nResize to at least 45 columns by 15 rows.\nPress q then Enter to quit.\n> "))
		return
	}
	accent, reset := "\x1b[1;36m", "\x1b[0m"
	if _, noColor := os.LookupEnv("NO_COLOR"); noColor {
		accent, reset = "", ""
	}
	fmt.Fprintf(w, "\n  %sMimi Remote%s  /  %s\n", accent, reset, linuxTerminalPageTitle(s.page))
	fmt.Fprintf(w, "  %s\n\n", strings.Repeat("─", min(width-4, 96)))
	if s.pair != nil {
		s.drawPair(w, width, height)
		return
	}
	content := s.content()
	rows := max(1, height-11)
	if s.pending != "" {
		// 确认期间任意非确认输入都会取消操作，必须一次显示完整提示。
		rows = height - 9
	}
	lines := wrappedTerminalLines(safeLinuxTerminalText(content), width-4)
	s.offset = max(0, min(s.offset, len(lines)-rows))
	end := min(len(lines), s.offset+rows)
	for _, line := range lines[s.offset:end] {
		fmt.Fprintln(w, "  "+terminalClip(line, width-4))
	}
	if end < len(lines) || s.offset > 0 {
		fmt.Fprintf(w, linuxText("  [%d–%d / %d]  n 下一页 · p 上一页\n", "  [%d–%d/%d]  n Next  p Back\n"), s.offset+1, end, len(lines))
	}
	fmt.Fprint(w, "\n")
	if s.pending != "" {
		fmt.Fprintf(w, linuxText("  输入 %s 确认，其他输入取消。\n", "  Type %s to confirm. Enter cancels.\n"), linuxConfirmationWord(s.pending))
		if linuxEnglish() {
			fmt.Fprint(w, "\n  Confirm › ")
			return
		}
	} else {
		fmt.Fprintln(w, "  "+terminalClip(linuxText("0 概览  1 Tailcat  2 Tailscale  3 局域网", "0 Home  1 Tailcat  2 Tailscale  3 LAN"), width-4))
		shortcuts := linuxText("4 诊断  5 日志  6 服务  r 刷新  q 退出", "4 Checks  5 Logs  6 Service  r Refresh  q Quit")
		if linuxEnglish() && len(shortcuts) > width-4 {
			shortcuts = "4 Check 5 Logs 6 Service r Refresh q Quit"
		}
		fmt.Fprintln(w, "  "+shortcuts)
	}
	fmt.Fprint(w, linuxText("\n  选择后按 Enter › ", "\n  Choose an option and press Enter › "))
}

func linuxTerminalPageTitle(page string) string {
	switch page {
	case "status":
		return linuxText("主机概览", "Host overview")
	case "service":
		return linuxText("服务管理", "Manage service")
	case "pair-tailcat":
		return linuxText("Tailcat · 内置连接", "Pair via Tailcat")
	case "pair-tailscale":
		return linuxText("Tailscale · 外部网络", "Pair via Tailscale")
	case "pair-lan":
		return linuxText("局域网配对", "Pair over LAN")
	case "doctor":
		return linuxText("诊断", "Diagnostics")
	case "logs":
		return linuxText("日志", "Logs")
	case "start":
		return linuxText("启动服务", "Start service")
	case "stop":
		return linuxText("停止服务", "Stop service")
	case "restart":
		return linuxText("重启服务", "Restart service")
	case "tailcat-enable":
		return linuxText("启用 Tailcat", "Enable Tailcat")
	case "tailcat-disable":
		return linuxText("关闭 Tailcat", "Disable Tailcat")
	case "tailcat-enter-managed":
		return linuxText("改用 Mimi 中转", "Switch to Mimi Relay")
	case "tailcat-exit-managed":
		return linuxText("停用 Mimi 中转", "Disable Mimi Relay")
	}
	return ""
}

func (s *linuxTerminalScreen) content() string {
	if s.pending != "" {
		switch s.pending {
		case "tailcat-enable":
			return linuxText(
				"Tailcat 当前未启用。\n\n启用后使用 Mimi 内置连接，无需外部 Tailscale 客户端。\n这会启动 Tailcat，并保存到当前主机配置。",
				"Tailcat is off.\n\nMimi can use Tailcat without a separate Tailscale app.\nThis starts Tailcat and saves the setting on this host.",
			)
		case "tailcat-disable":
			return linuxText(
				"关闭 Tailcat 会断开正在使用 Tailcat 的设备。\n\nagentd 和外部 Tailscale 服务继续运行。",
				"Disabling Tailcat disconnects devices using Tailcat.\n\nagentd and the separate Tailscale service will keep running.",
			)
		case "tailcat-enter-managed":
			return linuxText(
				"改用 Mimi 中转：开通过的手机经 Mimi 中转的服务器连接这台电脑，设备数按开通的名额限制。\n\n没开通的设备不受影响，继续走免费线路；已配对的设备不用重新扫码。",
				"Subscribed phones will use Mimi Relay up to your device limit.\n\nOther devices keep the free route. No need to pair again.",
			)
		case "tailcat-exit-managed":
			return linuxText(
				"停用 Mimi 中转：经 Mimi 中转接入的设备需要重新扫码，之后走免费线路。\n\n走免费线路、Tailscale 和局域网的设备不受影响。",
				"Devices using Mimi Relay must scan a new code to use the free route.\n\nOther connections stay active, including Tailscale and LAN.",
			)
		case "stop":
			return linuxText(
				"停止 Mimi Remote 服务会断开当前连接。\n\n之后可从托盘重新启动。",
				"Stopping Mimi Remote will disconnect all current sessions.\n\nYou can start the service again from the tray.",
			)
		case "restart":
			return linuxText(
				"重启 Mimi Remote 服务会暂时断开当前连接。",
				"Restarting Mimi Remote will briefly disconnect all current sessions.",
			)
		}
	}
	if s.output != "" && s.page != "status" {
		return s.output
	}
	if s.page == "service" {
		return linuxText(
			"主机服务\n\n  s  启动\n  t  重启\n  x  停止\n\n内置连接\n\n  e  启用 Tailcat\n  d  关闭 Tailcat",
			"Host service\n  s  Start service\n  t  Restart service\n  x  Stop service\n\nBuilt-in connection\n  e  Enable Tailcat\n  d  Disable Tailcat",
		)
	}
	state := s.app.snapshot()
	lines := []string{linuxText("服务     ", "Service     ") + state.title(), linuxText("Tailcat  ", "Tailcat     ") + state.tailcatTitle()}
	if state.HasStatus {
		if runtime := state.Status.RuntimeStatus; runtime != nil {
			for _, entry := range runtime.Runtimes {
				if entry.Enabled {
					lines = append(lines, fmt.Sprintf("%-11s %s", linuxAssistantTitle(entry), linuxRuntimeLabel(entry.State)))
				}
			}
		}
		lines = append(lines, "", linuxText("连接地址  ", "Address     ")+state.Status.Endpoint)
		if network := state.Status.NetworkStatus; network != nil {
			lines = append(lines, linuxNetworkSummary(*network))
		}
		lines = append(lines, linuxText("agentd    ", "agentd      ")+firstNonEmpty(state.Status.ServerVersion, state.Status.Version))
	}
	if state.Error != "" {
		lines = append(lines, "", linuxText("状态刷新失败：", "Refresh failed — ")+state.Error)
	}
	if state.TailcatError != "" {
		lines = append(lines, "", linuxText("Tailcat：", "Tailcat — ")+state.TailcatError)
	} else if state.Tailcat.Error != "" {
		lines = append(lines, "", linuxText("Tailcat：", "Tailcat — ")+state.Tailcat.Error)
	}
	lines = append(lines, "",
		linuxText("配对方式", "Pairing options"),
		linuxText("  1  Tailcat     内置连接", "  1  Tailcat     Built-in connection"),
		linuxText("  2  Tailscale   外部网络", "  2  Tailscale   External network"),
		linuxText("  3  局域网      同一网络，需先启用 LAN", "  3  LAN         Same network, LAN on"),
	)
	if s.output != "" {
		lines = append(lines, "", s.output)
	}
	return strings.Join(lines, "\n")
}

func (s *linuxTerminalScreen) drawPair(w io.Writer, width, height int) {
	code, err := qrcode.New(s.pair.PairURL, qrcode.Low)
	if err != nil {
		fmt.Fprint(w, linuxText("  无法生成二维码。输入 r 重试，q 退出。\n> ", "  QR code failed. r Retry  q Quit\n> "))
		return
	}
	bitmap := code.Bitmap() // includes the required quiet zone
	columns, rows := len(bitmap), (len(bitmap)+1)/2
	if columns+4 > width || rows+10 > height {
		message := fmt.Sprintf(linuxText(
			"二维码需要至少 %d 列 × %d 行。\n\n请放大窗口或调小终端字号，二维码会自动显示。",
			"QR code needs %d columns by %d rows.\n\nEnlarge the window or reduce the font.",
		), columns+4, rows+10)
		for _, line := range wrappedTerminalLines(message, max(1, width-4)) {
			if strings.TrimSpace(line) == "" {
				fmt.Fprintln(w)
				continue
			}
			fmt.Fprintln(w, "  "+line)
		}
	} else {
		// Fixed black-on-white cells make QR contrast independent of the theme.
		for y := 0; y < len(bitmap); y += 2 {
			fmt.Fprint(w, "  \x1b[30;47m")
			for x := 0; x < len(bitmap); x++ {
				top, bottom := bitmap[y][x], y+1 < len(bitmap) && bitmap[y+1][x]
				pixel := " "
				switch {
				case top && bottom:
					pixel = "█"
				case top:
					pixel = "▀"
				case bottom:
					pixel = "▄"
				}
				fmt.Fprint(w, pixel)
			}
			fmt.Fprint(w, "\x1b[0m\n")
		}
	}
	expires, _ := time.Parse(time.RFC3339Nano, s.pair.PairExpiresAt)
	fmt.Fprintf(w, linuxText("\n  用 Mimi Remote 扫码 · 有效至 %s\n", "\n  Scan in Mimi Remote — Expires at %s\n"), expires.Local().Format("15:04:05"))
	fmt.Fprint(w, linuxText("  r 重新生成  0 返回概览  q 退出\n\n  选择后按 Enter › ", "  r New code  0 Home  q Quit\n\n  Choose an option and press Enter › "))
}
