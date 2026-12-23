//go:build linux

package main

import (
	"bytes"
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode"
)

func TestLinuxTrayLanguage(t *testing.T) {
	for _, tc := range []struct {
		override, all, messages, lang, want string
	}{
		{"", "", "", "", "en"},
		{"", "", "", "zh_CN.UTF-8", "zh"},
		{"", "", "", "zh-Hant-TW", "zh"},
		{"", "", "en_US.UTF-8", "zh_CN", "en"},
		{"", "", "  ZH_tw@variant ", "en", "zh"},
		{"", "C.UTF-8", "zh_CN", "zh", "en"},
		{"", "POSIX", "", "zh", "en"},
		{"", "zh", "en", "en", "zh"},
		{"", "", "", "nl_NL.UTF-8", "en"},
		{"en", "zh_CN", "zh", "zh", "en"},
		{"ZH", "C", "", "en", "zh"},
		{"  en  ", "zh_CN", "", "", "en"},
		{"", "  ", " zh_CN ", "en", "zh"},
		{"invalid", "", "", "zh", "zh"},
	} {
		t.Setenv("MIMI_TRAY_LANG", tc.override)
		t.Setenv("LC_ALL", tc.all)
		t.Setenv("LC_MESSAGES", tc.messages)
		t.Setenv("LANG", tc.lang)
		if got := linuxText("zh", "en"); got != tc.want {
			t.Errorf("%+v selected %q", tc, got)
		}
	}
}

func checkEnglish(t *testing.T, value string) {
	t.Helper()
	if strings.ContainsFunc(value, func(r rune) bool { return unicode.Is(unicode.Han, r) }) {
		t.Errorf("untranslated text in %q", value)
	}
}

func TestLinuxTranslatedMenuPreservesActions(t *testing.T) {
	state := readyLinuxSnapshot()
	state.HasTailcat = true
	state.Tailcat = linuxTailcatStatus{Enabled: true, Running: true, Mode: "managed", PairedDeviceCount: 1}
	state.Status.RuntimeStatus = &runtimeStatus{Runtimes: []runtimeEntry{
		{Enabled: true, ID: "codex", State: "connected"},
		{Enabled: true, ID: "claude", State: "signed_out"},
		{Enabled: true, ID: "agy", State: "available"},
		{Enabled: true, ID: "deepseek", State: "unavailable"},
	}, Refreshing: true}
	state.Status.NetworkStatus = &networkStatus{Mode: "lan", AllowLAN: true}

	t.Setenv("MIMI_TRAY_LANG", "en")
	menu := &linuxDBusMenu{}
	menu.update(linuxMenuItems(state))
	for id, want := range map[int32]string{
		1: "Mimi Remote — Running", 20: "Codex — Connected", 21: "Claude Code — Signed out",
		22: "Antigravity — Available", 23: "DeepSeek — Unavailable", 100: "Open management window",
		120: "Create and copy pairing link", 119: "Copy current pairing link",
		112: "Manage service", 107: "Restart service…", 104: "Run diagnostics…", 109: "Quit tray",
	} {
		property, err := menu.GetProperty(id, "label")
		if err != nil || property.Value() != want {
			t.Errorf("item %d returned %v %v", id, property, err)
		}
	}
	for _, s := range []linuxTraySnapshot{state, {}, {Busy: true, Error: "offline"}, {HasStatus: true, HasTailcat: true}} {
		t.Setenv("MIMI_TRAY_LANG", "zh")
		zh := flattenLinuxMenu(linuxMenuItems(s))
		t.Setenv("MIMI_TRAY_LANG", "en")
		en := flattenLinuxMenu(linuxMenuItems(s))
		if len(zh) != len(en) {
			t.Fatal("translation changed menu length")
		}
		for i, item := range en {
			other := zh[i]
			if item.ID != other.ID || item.Action != other.Action || item.Enabled != other.Enabled || len(item.Children) != len(other.Children) {
				t.Errorf("translation changed action %d", item.ID)
			}
			if !item.Separator && item.Label == "" {
				t.Error("empty menu label", item.ID)
			}
			checkEnglish(t, item.Label)
		}
	}
	state.Status.NetworkStatus.PolicyChecked = true
	if got := state.title(); got != "Service needs attention" {
		t.Errorf("policy warning missing from %q", got)
	}
}

func TestLinuxTerminalTranslatedWarningsFit(t *testing.T) {
	t.Setenv("NO_COLOR", "1")
	s, _ := linuxTerminalFixture(t)
	for _, locale := range []string{"en", "zh"} {
		t.Setenv("MIMI_TRAY_LANG", locale)
		for _, action := range []string{"status", "service", "pair-tailcat", "pair-lan", "pair-tailscale", "logs", "doctor", "start", "restart", "stop", "tailcat-enable", "tailcat-disable", "tailcat-enter-managed", "tailcat-exit-managed"} {
			if linuxTerminalPageTitle(action) == "" {
				t.Fatal("missing title for", action)
			}
			s.page, s.pending = action, ""
			word := linuxConfirmationWord(action)
			if word != "" {
				s.pending = action
			}
			for _, width := range []int{45, 46, 49, 50, 51, 60, 80, 120} {
				var b bytes.Buffer
				s.draw(&b, width, 15, time.Now())
				text := terminalEscape.ReplaceAllString(b.String(), "")
				if locale == "en" {
					checkEnglish(t, text)
				}
				lines := strings.Split(text, "\n")
				if len(lines) > 15 {
					t.Errorf("%s overflow at %d columns", action, width)
				}
				for _, line := range lines {
					if terminalClip(line, width-1) != line {
						t.Errorf("%s wraps at %d columns: %q", action, width, line)
					}
				}
				if word != "" {
					if !strings.Contains(text, word) || strings.Contains(text, "n Next") || strings.Contains(text, "n 下一页") {
						t.Errorf("incomplete confirmation for %s at %d columns: %s", action, width, text)
					}
				} else if locale == "en" && (!strings.Contains(text, "q Quit") || !strings.Contains(text, "3 LAN")) {
					t.Errorf("shortcuts missing for %s at %d columns", action, width)
				}
			}
		}
	}
}

func TestLinuxEnglishPairingAndRedaction(t *testing.T) {
	t.Setenv("MIMI_TRAY_LANG", "en")
	s, _ := linuxTerminalFixture(t)
	s.selectAction("pair-tailscale")
	var b bytes.Buffer
	now := time.Now()
	s.draw(&b, 45, 15, now)
	if !strings.Contains(b.String(), "Enlarge the window") || strings.Contains(b.String(), "short-ticket") {
		t.Fatal("small terminal should only show resize instructions")
	}
	b.Reset()
	s.draw(&b, 220, 100, now.Add(2*time.Minute))
	if s.pair != nil || !strings.Contains(b.String(), "Pairing code expired") || strings.Contains(b.String(), "█") {
		t.Fatal("expired ticket retained")
	}
	s.app.controller.runner = func(context.Context, ...string) ([]byte, error) {
		return nil, &onboardingCLIError{Diagnostic: onboardingResolvedDiagnostic{
			Code: "tailscale_not_connected", Trusted: true, Step: "network_tailscale", Message: "raw private detail",
		}}
	}
	s.app.dispatch("pair-tailscale")
	if got := s.app.snapshot().UIError; got != "Connect to Tailscale and check again." {
		t.Errorf("unexpected pairing error %q", got)
	}
	raw := "large " + strings.Repeat("X", 100) + " end\nsecret=fixture-private\n/home/example/file\nnext line"
	lines := wrappedTerminalLines(safeLinuxTerminalText(raw), 41)
	joined := strings.Join(lines, "")
	checkEnglish(t, joined)
	if !strings.Contains(joined, strings.Repeat("X", 100)) || strings.Contains(joined, "fixture-private") || strings.Contains(joined, "/home/") || !strings.Contains(joined, "next line") {
		t.Errorf("wrapping broke content or redaction: %v", lines)
	}
}

func TestLinuxEnglishDiagnosticCatalog(t *testing.T) {
	t.Setenv("MIMI_TRAY_LANG", "en")
	for _, id := range platformCheckIDs("linux") {
		if linuxEnglishSteps[id] == "" {
			t.Error("missing English check title", id)
		}
	}
	for _, spec := range onboardingCodeCatalog {
		if !slices.Contains(spec.Platforms, "linux") {
			continue
		}
		got := englishLinuxDiagnostic(onboardingResolvedDiagnostic{Trusted: true, Code: spec.Code, Step: spec.Steps[0]})
		if got == "" || got == linuxEnglishFallback || strings.Contains(got, "{title}") {
			t.Error("missing English diagnostic", spec.Code)
		}
		checkEnglish(t, got)
	}
	for _, d := range []onboardingResolvedDiagnostic{
		{Code: "tailscale_disabled", Message: "untrusted"},
		{Trusted: true, Code: "unknown", Message: "unknown"},
	} {
		if got := formatLinuxTrayError(&onboardingCLIError{Diagnostic: d}); got != linuxEnglishFallback {
			t.Errorf("expected a safe fallback, got %q", got)
		}
	}
	if got := formatLinuxTrayError(errors.New("custom error")); got != "custom error" {
		t.Errorf("unexpected change to original error: %q", got)
	}
}

func TestLinuxTerminalPairFallbackFitsMinimumSize(t *testing.T) {
	t.Setenv("NO_COLOR", "1")
	s, _ := linuxTerminalFixture(t)
	s.pair = &linuxPairingInfo{
		PairURL:       "mimiremote://pair?pair_sig=" + strings.Repeat("a", 600),
		PairExpiresAt: time.Now().Add(time.Minute).Format(time.RFC3339Nano),
	}
	for _, tc := range []struct {
		locale, want string
	}{
		{"en", "QR code needs"},
		{"zh", "二维码需要至少"},
	} {
		t.Setenv("MIMI_TRAY_LANG", tc.locale)
		var b bytes.Buffer
		s.draw(&b, 45, 15, time.Now())
		text := terminalEscape.ReplaceAllString(b.String(), "")
		if tc.locale == "en" {
			checkEnglish(t, text)
		}
		if !strings.Contains(text, tc.want) {
			t.Fatalf("%s fallback missing %q: %s", tc.locale, tc.want, text)
		}
		lines := strings.Split(text, "\n")
		if len(lines) > 15 {
			t.Fatalf("%s fallback overflowed 15 rows: %d lines", tc.locale, len(lines))
		}
		for _, line := range lines {
			if terminalClip(line, 44) != line {
				t.Fatalf("%s fallback wraps at 45 columns: %q", tc.locale, line)
			}
		}
		joined := strings.Builder{}
		for _, line := range lines {
			joined.WriteString(strings.TrimSpace(line))
		}
		want := map[string]string{
			"en": "Enlarge the window or reduce the font.",
			"zh": "二维码会自动显示",
		}[tc.locale]
		if !strings.Contains(joined.String(), want) {
			t.Fatalf("%s fallback instruction was clipped: %s", tc.locale, text)
		}
	}
}

func TestLinuxRedactionIsIndependentOfLanguage(t *testing.T) {
	raw := strings.Join([]string{
		"plain user name",
		"authorization: Bearer fixture-secret",
		"https://user:pass@example.test/private",
		"/home/alice/.config/secret.json",
		"normal line",
	}, "\n")
	for _, locale := range []string{"en", "zh"} {
		t.Setenv("MIMI_TRAY_LANG", locale)
		redacted := redactTrayText(raw)
		if !strings.Contains(redacted, "plain user name") || !strings.Contains(redacted, "normal line") {
			t.Fatalf("%s redaction changed ordinary text: %q", locale, redacted)
		}
		for _, secret := range []string{"fixture-secret", "user:pass", "example.test", "/home/alice", "secret.json", "pair_sig"} {
			if strings.Contains(redacted, secret) {
				t.Fatalf("%s redaction leaked %q: %q", locale, secret, redacted)
			}
		}
		if strings.Count(redacted, "\n") != strings.Count(raw, "\n") {
			t.Fatalf("%s redaction changed line count: %q", locale, redacted)
		}
		if locale == "en" {
			checkEnglish(t, redacted)
		}
	}
}

func TestLinuxConfirmationWordsMatchAcrossLanguages(t *testing.T) {
	wants := map[string]string{
		"stop":                  "stop",
		"restart":               "restart",
		"tailcat-enable":        "enable",
		"tailcat-disable":       "disable",
		"tailcat-enter-managed": "managed",
		"tailcat-exit-managed":  "exit",
	}
	for action, want := range wants {
		t.Setenv("MIMI_TRAY_LANG", "en")
		en := linuxConfirmationWord(action)
		t.Setenv("MIMI_TRAY_LANG", "zh")
		zh := linuxConfirmationWord(action)
		if en != want || zh != want {
			t.Errorf("%s confirmation word en=%q zh=%q, want %q", action, en, zh, want)
		}
	}
}
