package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/setup"
)

func stubHandoffResolvers(t *testing.T, cfg config.Config) {
	t.Helper()
	oldResolver, oldSocket, oldLoad := handoffResolveRuntime, handoffSharedSocketPath, handoffLoadConfig
	t.Cleanup(func() {
		handoffResolveRuntime, handoffSharedSocketPath, handoffLoadConfig = oldResolver, oldSocket, oldLoad
	})
	handoffResolveRuntime = func(_ context.Context, req setup.RuntimeRequest) (setup.RuntimeCandidate, error) {
		switch {
		case req.Name == "codex":
			return setup.RuntimeCandidate{Path: "/opt/codex/bin/codex"}, nil
		case req.Name == "agy" && req.Pin == "/custom/agy":
			return setup.RuntimeCandidate{Path: req.Pin, Version: "1.6.4"}, nil
		case req.Name == "agy" && req.Pin == "":
			return setup.RuntimeCandidate{Path: "/usr/local/bin/agy", Version: "1.6.4"}, nil
		case req.Pin == "/custom/claude":
			return setup.RuntimeCandidate{Path: req.Pin}, nil
		case req.Pin == "":
			return setup.RuntimeCandidate{Path: "claude"}, nil
		default:
			return setup.RuntimeCandidate{}, errors.New("missing pin")
		}
	}
	handoffSharedSocketPath = func(env map[string]string) (string, error) {
		home := env["CODEX_HOME"]
		if home == "" {
			home = "/Users/me/.codex"
		}
		return filepath.Join(home, "app-server-control", "app-server-control.sock"), nil
	}
	handoffLoadConfig = func(string) (config.Config, error) { return cfg, nil }
}

func runHandoffForTest(t *testing.T, args ...string) (handoffCommand, error) {
	t.Helper()
	var out bytes.Buffer
	err := runHandoffCommandWithWriter(append([]string{"handoff-command"}, args...), &out)
	if err != nil {
		return handoffCommand{}, err
	}
	var command handoffCommand
	if err := json.Unmarshal(out.Bytes(), &command); err != nil {
		t.Fatalf("output is not JSON: %q", out.String())
	}
	return command, nil
}

func TestHandoffCommandCodexAttachesToSharedService(t *testing.T) {
	cfg := config.Config{}
	cfg.Codex.Env = map[string]string{"CODEX_HOME": "/Users/me/codex-home"}
	stubHandoffResolvers(t, cfg)
	dir := t.TempDir()
	command, err := runHandoffForTest(t, "--runtime", "codex", "--thread", "0190aaaa-bbbb-7ccc-8ddd-ffffffffffff", "--cwd", dir)
	if runtime.GOOS == "windows" {
		// Windows 的 Codex 共用服务不是 Unix socket，终端接不进去，必须明确拒绝而不是给出接不上的命令。
		if err == nil {
			t.Fatalf("windows must refuse terminal handoff, got %+v", command)
		}
		return
	}
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"/opt/codex/bin/codex", "resume", "0190aaaa-bbbb-7ccc-8ddd-ffffffffffff", "--remote",
		"unix:///Users/me/codex-home/app-server-control/app-server-control.sock"}
	if strings.Join(command.Argv, "|") != strings.Join(want, "|") || command.CWD != dir {
		t.Fatalf("command = %+v", command)
	}
	if command.Env["CODEX_HOME"] != "/Users/me/codex-home" || len(command.Env) != 1 {
		t.Fatalf("env = %v, want only CODEX_HOME", command.Env)
	}
}

func TestHandoffCommandCodexRefusesRemoteSSHTransport(t *testing.T) {
	cfg := config.Config{}
	cfg.AppServer.Transport = "ssh"
	stubHandoffResolvers(t, cfg)
	if _, err := runHandoffForTest(t, "--runtime", "codex", "--thread", "0190aaaa-bbbb", "--cwd", t.TempDir()); err == nil {
		t.Fatal("remote SSH backends cannot be continued in a local terminal")
	}
}

func TestHandoffCommandClaudePrefersAdapterCLI(t *testing.T) {
	cfg := config.Config{}
	cfg.Claude.Env = map[string]string{"CLAUDE_BRIDGE_CLAUDE_BIN": "/custom/claude"}
	stubHandoffResolvers(t, cfg)
	dir := t.TempDir()
	command, err := runHandoffForTest(t, "--runtime", "claude", "--thread", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", "--cwd", dir)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(command.Argv, " ") != "/custom/claude --resume aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee" {
		t.Fatalf("argv = %v", command.Argv)
	}
	if command.Env != nil {
		t.Fatalf("env = %v, want none when CLAUDE_CONFIG_DIR is unset", command.Env)
	}

	// A missing pin must be corrected before using an automatic installation.
	cfg.Claude.Env["CLAUDE_BRIDGE_CLAUDE_BIN"] = "/gone/claude"
	stubHandoffResolvers(t, cfg)
	command, err = runHandoffForTest(t, "--runtime", "claude", "--thread", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", "--cwd", dir)
	if err == nil {
		t.Fatal("handoff ignored a missing pin")
	}
	delete(cfg.Claude.Env, "CLAUDE_BRIDGE_CLAUDE_BIN")
	stubHandoffResolvers(t, cfg)
	command, err = runHandoffForTest(t, "--runtime", "claude", "--thread", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", "--cwd", dir)
	if err != nil || command.Argv[0] != "claude" {
		t.Fatalf("fallback argv = %v err = %v", command.Argv, err)
	}
}

func TestHandoffCommandRejectsUnsafeInput(t *testing.T) {
	stubHandoffResolvers(t, config.Config{})
	dir := t.TempDir()
	file := filepath.Join(dir, "file")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	cases := [][]string{
		{"--runtime", "codex", "--thread", "abc; rm -rf ~", "--cwd", dir},
		{"--runtime", "codex", "--thread", "'$(id)'-0000", "--cwd", dir},
		{"--runtime", "codex", "--thread", "0190aaaa-bbbb", "--cwd", "relative/path"},
		{"--runtime", "codex", "--thread", "0190aaaa-bbbb", "--cwd", file},
		{"--runtime", "codex", "--thread", "0190aaaa-bbbb", "--cwd", filepath.Join(dir, "missing")},
		{"--runtime", "agy", "--thread", "abc; rm -rf ~", "--cwd", dir},
		{"--runtime", "agy", "--thread", "", "--cwd", dir},
		{"--runtime", "agy", "--thread", "short", "--cwd", dir},
		{"--runtime", "agy", "--thread", "0190aaaa-bbbb", "--cwd", "relative/path"},
		{"--runtime", "agy", "--thread", "0190aaaa-bbbb", "--cwd", file},
		{"--runtime", "agy", "--thread", "0190aaaa-bbbb", "--cwd", filepath.Join(dir, "missing")},
		{"--runtime", "deepseek", "--thread", "0190aaaa-bbbb", "--cwd", dir},
	}
	for _, args := range cases {
		if _, err := runHandoffForTest(t, args...); err == nil {
			t.Errorf("expected rejection for %v", args)
		}
	}
}

// 适配器在 CLAUDE_CONFIG_DIR 下找会话；终端不带上它就会去默认目录，接不上这条会话。
func TestHandoffCommandCarriesSessionLocationOnly(t *testing.T) {
	cfg := config.Config{}
	cfg.Claude.Env = map[string]string{
		"CLAUDE_CONFIG_DIR":        "/srv/claude-config",
		"ANTHROPIC_API_KEY":        "secret",
		"CLAUDE_BRIDGE_CLAUDE_BIN": "/custom/claude",
	}
	stubHandoffResolvers(t, cfg)
	command, err := runHandoffForTest(t, "--runtime", "claude", "--thread", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", "--cwd", t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if len(command.Env) != 1 || command.Env["CLAUDE_CONFIG_DIR"] != "/srv/claude-config" {
		t.Fatalf("env = %v, want only CLAUDE_CONFIG_DIR", command.Env)
	}

	home, err := os.UserHomeDir()
	if err != nil {
		t.Skip("no home directory")
	}
	if got := handoffEnv("claude", map[string]string{"CLAUDE_CONFIG_DIR": "~/claude-alt"}); got["CLAUDE_CONFIG_DIR"] != filepath.Join(home, "claude-alt") {
		t.Fatalf("tilde not expanded: %v", got)
	}
}

func TestWindowsCodexHandoffIsExplicitAndLocal(t *testing.T) {
	cfg := config.Config{}
	cfg.AppServer.Transport = "ws"
	cfg.AppServer.Managed = true
	cfg.Codex.Env = map[string]string{"CODEX_HOME": t.TempDir(), "UNRELATED": "fixture"}
	stubHandoffResolvers(t, cfg)
	dir := t.TempDir()
	id := "0190aaaa-bbbb-7ccc-8ddd-ffffffffffff"
	cmd, err := runHandoffForTest(t, "--runtime", "codex", "--windows-local", "--thread", id, "--cwd", dir)
	if runtime.GOOS != "windows" {
		if err == nil {
			t.Fatal("Windows-only flag accepted on another platform")
		}
		cmd, err = windowsCodexHandoff(cfg, id, dir)
	}
	if err != nil || cmd.CWD != dir || len(cmd.Argv) != 3 || cmd.Argv[1] != "resume" || cmd.Argv[2] != id ||
		len(cmd.Env) != 1 || cmd.Env["CODEX_HOME"] != cfg.Codex.Env["CODEX_HOME"] {
		t.Fatalf("unexpected Windows local command: %+v, %v", cmd, err)
	}
	if _, err := runHandoffForTest(t, "--runtime", "claude", "--windows-local", "--thread", id, "--cwd", dir); err == nil {
		t.Fatal("Windows Codex local flag accepted for Claude")
	}
	for _, change := range []func(*config.Config){
		func(c *config.Config) { c.AppServer.Transport = "ssh" },
		func(c *config.Config) { c.AppServer.Managed = false },
		func(c *config.Config) { c.Codex.Enabled = new(bool) },
		func(c *config.Config) { c.Onboarding.Confirmed = new(bool) },
	} {
		blocked := cfg
		change(&blocked)
		if _, err := windowsCodexHandoff(blocked, id, dir); err == nil {
			t.Fatal("local resume must require a confirmed, enabled, managed local runtime")
		}
	}
}

func TestHandoffCommandAgyBuildsConversationCommandAndIsolatesHostEnv(t *testing.T) {
	t.Setenv("ANTIGRAVITY_APP_DATA_DIR", "antigravity")
	t.Setenv("ANTIGRAVITY_CSRF_TOKEN", "host-secret")
	t.Setenv("__CFBundleIdentifier", "com.google.antigravity")

	cfg := config.Config{}
	cfg.Agy.Env = map[string]string{
		"AGY_ADAPTER_AGY_BIN":      "/custom/agy",
		"ANTIGRAVITY_APP_DATA_DIR": "antigravity",
		"__CFBundleIdentifier":     "com.google.antigravity",
		"HTTPS_PROXY":              "http://127.0.0.1:8888",
	}
	stubHandoffResolvers(t, cfg)
	var captured setup.RuntimeRequest
	origResolve := handoffResolveRuntime
	handoffResolveRuntime = func(ctx context.Context, req setup.RuntimeRequest) (setup.RuntimeCandidate, error) {
		captured = req
		return origResolve(ctx, req)
	}

	dir := t.TempDir()
	threadID := "11111111-2222-4333-8444-555555555555"
	command, err := runHandoffForTest(t, "--runtime", "agy", "--thread", threadID, "--cwd", dir)
	if err != nil {
		t.Fatal(err)
	}
	if captured.Name != "agy" || captured.MinimumVersion != minimumAgyHandoffVersion || captured.Pin != "/custom/agy" {
		t.Fatal("unexpected agy runtime, minimum version or pinned CLI")
	}
	for _, entry := range captured.Environment {
		if strings.HasPrefix(entry, "ANTIGRAVITY_") || strings.HasPrefix(entry, "__CFBundleIdentifier=") {
			t.Fatal("host Antigravity env leaked into resolver")
		}
	}
	wantArgv := []string{"/custom/agy", "--conversation", threadID}
	if strings.Join(command.Argv, "|") != strings.Join(wantArgv, "|") || command.CWD != dir {
		t.Fatalf("command = %+v, want argv %v", command, wantArgv)
	}
	if command.Env != nil {
		t.Fatal("expected no proxy or host vars in the handoff command")
	}
	wantUnset := []string{"__CFBundleIdentifier", "ANTIGRAVITY_*"}
	if strings.Join(command.UnsetEnv, "|") != strings.Join(wantUnset, "|") {
		t.Fatalf("unsetEnv = %v, want %v", command.UnsetEnv, wantUnset)
	}

	// 自定义隔离数据目录和覆盖 HOME 时，分别经官方全局参数与最小 Env 透传，不泄漏代理或宿主变量。
	cfg.Agy.Env["AGY_ADAPTER_GEMINI_DIR"] = ".gemini-isolated"
	cfg.Agy.Env["AGY_ADAPTER_APP_DATA_DIR"] = "antigravity-custom"
	cfg.Agy.Env["HOME"] = t.TempDir()
	stubHandoffResolvers(t, cfg)
	command, err = runHandoffForTest(t, "--runtime", "agy", "--thread", threadID, "--cwd", dir)
	if err != nil {
		t.Fatal(err)
	}
	wantCustomArgv := []string{"/custom/agy", "--gemini_dir", ".gemini-isolated", "--app_data_dir", "antigravity-custom", "--conversation", threadID}
	if strings.Join(command.Argv, "|") != strings.Join(wantCustomArgv, "|") {
		t.Fatalf("custom argv = %v, want %v", command.Argv, wantCustomArgv)
	}
	if len(command.Env) != 1 || command.Env["HOME"] != cfg.Agy.Env["HOME"] {
		t.Fatal("expected only the configured HOME")
	}

	// 旧版 agy 不支持 --conversation，返回明确升级提示。
	handoffResolveRuntime = func(_ context.Context, _ setup.RuntimeRequest) (setup.RuntimeCandidate, error) {
		return setup.RuntimeCandidate{Path: "/custom/agy", Version: "1.5.14"}, setup.ErrRuntimeIncompatible
	}
	if _, err := runHandoffForTest(t, "--runtime", "agy", "--thread", threadID, "--cwd", dir); err == nil || !strings.Contains(err.Error(), minimumAgyHandoffVersion) {
		t.Fatalf("expected incompatible version error mentioning %s, got %v", minimumAgyHandoffVersion, err)
	}
}

func TestHandoffCommandAgyReportsMissingOrUnknownVersionCliAndExpandsHome(t *testing.T) {
	cfg := config.Config{}
	cfg.Agy.Env = map[string]string{"HOME": "~/agy-home"}
	stubHandoffResolvers(t, cfg)
	dir := t.TempDir()
	threadID := "11111111-2222-4333-8444-555555555555"

	handoffResolveRuntime = func(_ context.Context, _ setup.RuntimeRequest) (setup.RuntimeCandidate, error) {
		return setup.RuntimeCandidate{}, errors.New("agy not found")
	}
	if _, err := runHandoffForTest(t, "--runtime", "agy", "--thread", threadID, "--cwd", dir); err == nil || !strings.Contains(err.Error(), "找不到可用的 Antigravity CLI") {
		t.Fatalf("expected missing CLI error, got %v", err)
	}

	// 不兼容且解析结果没有版本号时，仍要提示最低需要 1.5.16。
	handoffResolveRuntime = func(_ context.Context, _ setup.RuntimeRequest) (setup.RuntimeCandidate, error) {
		return setup.RuntimeCandidate{Path: "/custom/agy"}, setup.ErrRuntimeIncompatible
	}
	if _, err := runHandoffForTest(t, "--runtime", "agy", "--thread", threadID, "--cwd", dir); err == nil || !strings.Contains(err.Error(), "版本过旧") || !strings.Contains(err.Error(), minimumAgyHandoffVersion) {
		t.Fatalf("expected generic old-version error mentioning %s, got %v", minimumAgyHandoffVersion, err)
	}

	var probeEnv []string
	handoffResolveRuntime = func(_ context.Context, req setup.RuntimeRequest) (setup.RuntimeCandidate, error) {
		probeEnv = req.Environment
		return setup.RuntimeCandidate{Path: "/custom/agy", Version: "1.6.4"}, nil
	}
	command, err := runHandoffForTest(t, "--runtime", "agy", "--thread", threadID, "--cwd", dir)
	if err != nil {
		t.Fatal(err)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		t.Skip("no home directory")
	}
	if len(command.Env) != 1 || command.Env["HOME"] != filepath.Join(home, "agy-home") {
		t.Fatal("expected only the expanded HOME")
	}
	if !slices.Contains(probeEnv, "HOME="+command.Env["HOME"]) {
		t.Fatal("runtime discovery and terminal must use the same HOME")
	}
	cfg.Agy.Env["HOME"] = "relative-home"
	if _, err := runHandoffForTest(t, "--runtime", "agy", "--thread", threadID, "--cwd", dir); err == nil || !strings.Contains(err.Error(), "HOME") {
		t.Fatal("relative HOME would change when the terminal enters the project")
	}
}

func TestHandoffCommandClaudeRequiresCanonicalUUID(t *testing.T) {
	dir := t.TempDir()
	stubHandoffResolvers(t, config.Config{})
	for _, id := range []string{
		"notification-identifier",
		"aaaaaaaaaaaa4aaa8aaaaaaaaaaaaaaa",
		"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeeg",
		"00000000-0000-0000-0000-000000000000",
	} {
		if _, err := runHandoffForTest(t, "--runtime", "claude", "--thread", id, "--cwd", dir); err == nil || !strings.Contains(err.Error(), "UUID") {
			t.Fatal("Claude handoff must reject a non-canonical session ID")
		}
	}
}
