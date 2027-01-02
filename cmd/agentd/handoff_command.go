package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/appserver"
	"github.com/gaixianggeng/mimi-remote/internal/claudebridge"
	"github.com/gaixianggeng/mimi-remote/internal/claudeenv"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	agentsetup "github.com/gaixianggeng/mimi-remote/internal/setup"
)

// handoffCommand 是在本机终端继续一条会话所需的命令（#991）。电脑端 App 拿它生成终端脚本；
// 这里只读配置、不启动任何进程，路径解析与服务端保持一致。
type handoffCommand struct {
	CWD  string   `json:"cwd"`
	Argv []string `json:"argv"`
	// Env 是终端里必须与 Mimi 保持一致的环境变量，否则会去另一个目录找会话。
	Env map[string]string `json:"env,omitempty"`
	// UnsetEnv 是终端启动前需要剥离的宿主环境变量名或前缀通配（如 ANTIGRAVITY_*），
	// 避免桌面版或 IDE 集成终端泄漏的变量把 CLI 重定向到错误的数据目录。
	UnsetEnv []string `json:"unsetEnv,omitempty"`
}

// agy 1.5.16 起支持 --conversation <id> 直接续接 CLI 来源会话（#1683）。
const minimumAgyHandoffVersion = "1.5.16"

// 只透传决定会话存放位置的变量；其余配置（代理、令牌等）不进终端脚本。
var handoffEnvKeys = map[string][]string{
	"codex":  {"CODEX_HOME"},
	"claude": {"CLAUDE_CONFIG_DIR"},
}

func handoffEnv(runtimeID string, env map[string]string) map[string]string {
	out := map[string]string{}
	for _, key := range handoffEnvKeys[runtimeID] {
		value := strings.TrimSpace(env[key])
		if value == "" {
			continue
		}
		if value == "~" || strings.HasPrefix(value, "~/") {
			if home, err := os.UserHomeDir(); err == nil {
				value = filepath.Join(home, strings.TrimPrefix(value, "~"))
			}
		}
		out[key] = value
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// 会话 ID 只允许字母、数字和连字符：它会进入终端脚本的参数。
var handoffThreadIDPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9-]{7,63}$`)

// 测试替换点。
var (
	handoffResolveRuntime   = agentsetup.ResolveRuntime
	handoffSharedSocketPath = appserver.SharedLocalSocketPath
	handoffLoadConfig       = config.LoadForDoctor
)

func runHandoffCommand(args []string) error {
	return runHandoffCommandWithWriter(args, os.Stdout)
}

func runHandoffCommandWithWriter(args []string, out io.Writer) error {
	fs := flag.NewFlagSet("handoff-command", flag.ContinueOnError)
	windowsLocal := fs.Bool("windows-local", false, "在 Windows 使用本机 Codex 历史记录继续，不连接共享服务")
	configPath := fs.String("config", config.DefaultPath(), "配置文件路径")
	runtimeID := fs.String("runtime", "", "codex、claude 或 agy")
	threadID := fs.String("thread", "", "会话 ID")
	cwd := fs.String("cwd", "", "会话的工作目录（绝对路径）")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	if strings.TrimSpace(*runtimeID) == "claude" && !claudebridge.ValidHandoffUUID(*threadID) {
		return errors.New("handoff-command --thread 必须是有效的 Claude 会话 UUID")
	}
	if !handoffThreadIDPattern.MatchString(*threadID) {
		return errors.New("handoff-command --thread 不是有效的会话 ID")
	}
	dir := filepath.Clean(strings.TrimSpace(*cwd))
	if !filepath.IsAbs(dir) {
		return errors.New("handoff-command --cwd 必须是绝对路径")
	}
	if info, err := os.Stat(dir); err != nil || !info.IsDir() {
		return fmt.Errorf("会话的工作目录不存在：%s", dir)
	}
	cfg, err := handoffLoadConfig(*configPath)
	if err != nil {
		return err
	}
	var command handoffCommand
	if *windowsLocal {
		if runtime.GOOS != "windows" || *runtimeID != "codex" {
			return errors.New("本机历史记录模式只适用于 Windows 上的 Codex")
		}
		command, err = windowsCodexHandoff(cfg, *threadID, dir)
	} else {
		command, err = buildHandoffCommand(cfg, strings.TrimSpace(*runtimeID), *threadID, dir)
	}
	if err != nil {
		return err
	}
	encoder := json.NewEncoder(out)
	encoder.SetEscapeHTML(false)
	return encoder.Encode(command)
}

// Windows 无法通过 Unix socket 共享终端。仅在用户选择本机终端且 WinUI 已复核
// 会话空闲后，按服务配置定位本机历史记录。原共享服务模式仍然拒绝 Windows。
func windowsCodexHandoff(cfg config.Config, threadID, cwd string) (handoffCommand, error) {
	if !cfg.WorkspaceConfirmed() || !cfg.Codex.IsEnabled() {
		return handoffCommand{}, errors.New("请先确认工作目录并启用 Codex")
	}
	if cfg.AppServer.Transport != "ws" || !cfg.AppServer.Managed {
		return handoffCommand{}, errors.New("仅支持在本机管理的 Codex 会话")
	}
	cli, err := handoffResolveRuntime(context.Background(), agentsetup.CodexRuntime(cfg.Codex, "ws"))
	if err != nil {
		return handoffCommand{}, fmt.Errorf("找不到 Codex CLI：%w", err)
	}
	return handoffCommand{
		CWD:  cwd,
		Argv: []string{cli.Path, "resume", threadID},
		Env:  handoffEnv("codex", cfg.Codex.Env),
	}, nil
}

func buildHandoffCommand(cfg config.Config, runtimeID, threadID, cwd string) (handoffCommand, error) {
	switch runtimeID {
	case "codex":
		// 终端接入与 Mimi 相同的共用服务，两边可以同时使用，不产生写入冲突。
		if !appserver.SupportsSharedLocalTransport() {
			return handoffCommand{}, errors.New("这台电脑不支持在终端接入共用的 Codex 服务")
		}
		if strings.EqualFold(strings.TrimSpace(cfg.AppServer.Transport), "ssh") {
			return handoffCommand{}, errors.New("Codex 服务在另一台主机上，不能在这台电脑的终端里继续")
		}
		cli, err := handoffResolveRuntime(context.Background(), agentsetup.CodexRuntime(cfg.Codex, "local"))
		if err != nil {
			return handoffCommand{}, fmt.Errorf("找不到 Codex CLI：%w", err)
		}
		socket, err := handoffSharedSocketPath(cfg.Codex.Env)
		if err != nil {
			return handoffCommand{}, err
		}
		return handoffCommand{
			CWD:  cwd,
			Argv: []string{cli.Path, "resume", threadID, "--remote", "unix://" + socket},
			Env:  handoffEnv("codex", cfg.Codex.Env),
		}, nil
	case "claude":
		// 这里只生成命令；调用方应在交接确认释放后再启动终端。
		cli, err := handoffResolveRuntime(context.Background(), agentsetup.ClaudeRuntime(cfg.Claude, "", claudeenv.Build(cfg.Claude.Env)))
		if err != nil {
			return handoffCommand{}, err
		}
		return handoffCommand{CWD: cwd, Argv: []string{cli.Path, "--resume", threadID}, Env: handoffEnv("claude", cfg.Claude.Env)}, nil
	case "agy":
		// 解析 CLI 与终端启动都必须剥离 ANTIGRAVITY_* 与 __CFBundleIdentifier，
		// 确保 agy 读写 CLI 数据目录而不是桌面版目录（#1683）。
		env := agybridge.BuildEnv(cfg.Agy.Env)
		var accountEnv map[string]string
		if strings.TrimSpace(cfg.Agy.Env["HOME"]) != "" {
			home := agybridge.AgyAccountHome(env)
			if !filepath.IsAbs(home) {
				return handoffCommand{}, errors.New("Antigravity 的 HOME 必须是绝对路径或以 ~/ 开头")
			}
			accountEnv = map[string]string{"HOME": home}
		}
		cli, err := handoffResolveRuntime(context.Background(), agentsetup.AgyRuntime(cfg.Agy, minimumAgyHandoffVersion, env))
		if err != nil {
			if errors.Is(err, agentsetup.ErrRuntimeIncompatible) {
				if strings.TrimSpace(cli.Version) != "" {
					return handoffCommand{}, fmt.Errorf("Antigravity CLI %s 过旧，需要 %s 或更新版本才能在终端继续会话。请升级 agy 后重试。", cli.Version, minimumAgyHandoffVersion)
				}
				return handoffCommand{}, fmt.Errorf("Antigravity CLI 版本过旧，需要 %s 或更新版本才能在终端继续会话。请升级 agy 后重试。", minimumAgyHandoffVersion)
			}
			return handoffCommand{}, fmt.Errorf("找不到可用的 Antigravity CLI：%w", err)
		}
		argv := append([]string{cli.Path}, agybridge.AgyAccountArgs(env)...)
		argv = append(argv, "--conversation", threadID)
		return handoffCommand{
			CWD:      cwd,
			Argv:     argv,
			Env:      accountEnv,
			UnsetEnv: []string{"__CFBundleIdentifier", "ANTIGRAVITY_*"},
		}, nil
	default:
		return handoffCommand{}, errors.New("handoff-command --runtime 只能是 codex、claude 或 agy")
	}
}
