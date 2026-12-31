//go:build linux

package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/godbus/dbus/v5"
)

type linuxTrayApplication struct {
	ctx              context.Context
	controller       *linuxController
	notifier         *linuxNotifier
	mu               sync.Mutex
	state            linuxTraySnapshot
	operation        chan struct{}
	cancel           context.CancelFunc
	pairRequest      *linuxPairCopyRequest
	pairExpiryCancel context.CancelFunc
	pairTickInterval time.Duration
	pairVault        pairingLinkVault
	clipboardCopy    func(context.Context, string) error
	terminalOpener   func(string)
}

func main() {
	if len(os.Args) == 2 && (os.Args[1] == "version" || os.Args[1] == "--version") {
		fmt.Println(releaseVersion)
		return
	}
	fs := flag.NewFlagSet("mimi-remote-tray", flag.ExitOnError)
	agent := fs.String("agent", "", linuxText("agentd 的绝对路径（默认与托盘二进制同目录）", "Full path to agentd (defaults to the same folder as the tray)"))
	show := fs.Bool("show", false, linuxText("在终端中打开管理界面", "Open the management window in a terminal"))
	// Older desktop entries may still pass this flag. All menus now use clipboard pairing.
	fs.Bool("inline-qr", false, linuxText("兼容旧版桌面入口", "Keep compatibility with older desktop shortcuts"))
	terminal := fs.String("terminal", "", linuxText("在当前终端中打开指定管理页面", "Open a management page in this terminal"))
	quit := fs.Bool("quit", false, linuxText("退出现有托盘实例，保持 agentd 运行", "Quit the tray and leave agentd running"))
	_ = fs.Parse(os.Args[1:])
	if *terminal != "" {
		if err := runLinuxTerminal(*agent, *terminal); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	if err := runLinuxTray(*agent, *show, *quit); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
func runLinuxTray(agent string, show, quit bool) error {
	conn, err := dbus.ConnectSessionBus()
	if err != nil {
		if quit {
			return errors.New(linuxText("无法连接桌面会话 D-Bus，未能确认现有托盘已退出", "Cannot reach the desktop session bus to confirm that the tray closed."))
		}
		return errors.New(linuxText("无法连接桌面会话 D-Bus，请在登录后的 Linux 桌面启动托盘", "Cannot reach the session bus. Start the tray from your Linux desktop."))
	}
	defer conn.Close()
	if quit {
		return quitLinuxTray(conn)
	}
	reply, err := conn.RequestName(linuxTrayBusName, dbus.NameFlagDoNotQueue)
	if err != nil {
		return err
	}
	if reply != dbus.RequestNameReplyPrimaryOwner {
		if show {
			return requestLinuxTrayControl(conn, "Show")
		}
		return nil
	}
	controller, err := newLinuxController(agent)
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	app := &linuxTrayApplication{ctx: ctx, cancel: cancel, controller: controller, operation: make(chan struct{}, 1)}
	defer app.clearMenuPair()
	notifier, err := newLinuxNotifier(conn, app.dispatchMenuEvent, app.dispatch, cancel)
	if err != nil {
		return err
	}
	app.notifier = notifier
	go notifier.watch(ctx)
	go app.refreshLoop()
	if show {
		app.showTerminal("status")
	}
	<-ctx.Done()
	return nil
}
func (a *linuxTrayApplication) snapshot() linuxTraySnapshot {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.state
}
func (a *linuxTrayApplication) update(change func(*linuxTraySnapshot)) {
	a.mu.Lock()
	defer a.mu.Unlock()
	change(&a.state)
	if a.notifier != nil {
		a.notifier.publish(a.state)
	}
}
func (a *linuxTrayApplication) refreshLoop() {
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for {
		a.refresh(false)
		select {
		case <-a.ctx.Done():
			return
		case <-ticker.C:
		}
	}
}
func (a *linuxTrayApplication) refresh(manual bool) {
	select {
	case a.operation <- struct{}{}:
		defer func() { <-a.operation }()
	default:
		return
	}
	a.update(func(s *linuxTraySnapshot) { s.Busy = true })
	a.readStatus(manual)
	a.update(func(s *linuxTraySnapshot) { s.Busy = false })
}
func (a *linuxTrayApplication) readStatus(manual bool) error {
	ctx, cancel := context.WithTimeout(a.ctx, 35*time.Second)
	defer cancel()
	status, err := a.controller.status(ctx, manual)
	a.update(func(s *linuxTraySnapshot) {
		if err != nil {
			s.Error = redactTrayText(formatLinuxTrayError(err))
			return
		}
		s.Status = status
		s.HasStatus = true
		s.Error = ""
	})
	if err == nil {
		tailcat, tailcatErr := a.controller.tailcatStatus(ctx)
		a.update(func(s *linuxTraySnapshot) {
			s.TailcatError = ""
			if tailcatErr != nil {
				s.TailcatError = redactTrayText(formatLinuxTrayError(tailcatErr))
				return
			}
			s.Tailcat, s.HasTailcat = tailcat, true
		})
	}
	return err
}
func (a *linuxTrayApplication) dispatch(action string) {
	if run := a.prepareMenuAction(action); run != nil {
		run()
	}
}

func (a *linuxTrayApplication) dispatchMenuEvent(action string) {
	if run := a.prepareMenuAction(action); run != nil {
		go run()
	}
}

// Reserve or clear the ticket before acknowledging the menu event. Only the
// slow CLI and terminal work runs asynchronously for D-Bus callers.
func (a *linuxTrayApplication) prepareMenuAction(action string) func() {
	switch action {
	case "pair-tailcat", "pair-tailscale", "pair-lan":
		return a.prepareMenuPair(action)
	case "quit":
		a.clearMenuPair()
		a.cancel()
	case "refresh":
		return func() { a.refresh(true) }
	case "copy-pair-link", "copy":
		a.update(a.copyPairLinkLocked)
	case "copy-endpoint":
		return a.copyEndpoint
	case "leave-pair-page":
		a.clearMenuPair()
	case "menu-closed":
		a.closeMenuPair()
	default:
		a.clearMenuPair()
		return func() { a.showTerminal(action) }
	}
	return nil
}

func (a *linuxTrayApplication) copyEndpoint() {
	endpoint := strings.TrimSpace(a.snapshot().Status.Endpoint)
	if endpoint == "" {
		a.update(func(s *linuxTraySnapshot) {
			s.UIError = linuxText("连接地址尚不可用，请刷新状态后重试", "No connection address yet. Refresh the status and try again.")
		})
		return
	}
	copyFn := a.clipboardCopy
	if copyFn == nil {
		copyFn = copyLinuxClipboardText
	}
	if err := copyFn(a.ctx, endpoint); err != nil {
		// Stay in the tray so the user can retry without opening a terminal.
		a.update(func(s *linuxTraySnapshot) {
			s.UIError = linuxText("无法复制连接地址，请检查剪贴板工具后重试", "Could not copy the address. Check the clipboard tool and try again.")
		})
		return
	}
	a.update(func(s *linuxTraySnapshot) {
		s.UIError = ""
	})
}

func copyLinuxClipboardText(ctx context.Context, text string) error {
	if strings.TrimSpace(text) == "" {
		return errors.New(linuxText("没有可复制的内容", "Nothing to copy"))
	}
	if ctx == nil {
		ctx = context.Background()
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	var cmd *exec.Cmd
	if os.Getenv("WAYLAND_DISPLAY") != "" {
		if path, err := exec.LookPath("wl-copy"); err == nil {
			cmd = exec.CommandContext(ctx, path, "--type", "text/plain")
		}
	} else if os.Getenv("DISPLAY") != "" {
		if path, err := exec.LookPath("xclip"); err == nil {
			cmd = exec.CommandContext(ctx, path, "-selection", "clipboard")
		} else if path, err := exec.LookPath("xsel"); err == nil {
			cmd = exec.CommandContext(ctx, path, "--clipboard", "--input")
		}
	}
	if cmd == nil {
		return errors.New(linuxText("未找到剪贴板工具（wl-copy / xclip / xsel）", "Install a clipboard tool (wl-copy, xclip or xsel)."))
	}
	// Pass content exclusively via stdin so short-lived tickets never appear in argv.
	cmd.Stdin = strings.NewReader(text)
	cmd.WaitDelay = time.Second
	return cmd.Run()
}
func linuxPerformTimeout(action string) time.Duration {
	switch {
	case action == "start" || action == "restart":
		return trayCommandTimeout("linux", action)
	case action == "pair-tailcat":
		return trayCommandTimeout("linux", "tailcat", "pair")
	case strings.HasPrefix(action, "pair-"):
		return trayCommandTimeout("linux", "pair")
	case action == "doctor":
		return trayCommandTimeout("linux", "doctor", "--fix")
	case strings.HasPrefix(action, "tailcat-"):
		return trayCommandTimeout("linux", "tailcat", strings.TrimPrefix(action, "tailcat-"))
	default:
		return trayCommandTimeout("linux", action)
	}
}

func (a *linuxTrayApplication) perform(action string) (string, *linuxPairingInfo, error) {
	select {
	case a.operation <- struct{}{}:
		defer func() { <-a.operation }()
	default:
		return "", nil, errors.New(linuxText("正在执行其他操作，请稍后重试", "Another action is in progress. Try again shortly."))
	}
	allowed := false
	state := a.snapshot()
	for _, item := range flattenLinuxMenu(linuxMenuItems(state)) {
		if item.Action == action && item.Enabled {
			allowed = true
		}
	}
	if !allowed {
		return "", nil, errors.New(linuxText("当前状态下该操作不可用，请先刷新状态", "This action is unavailable. Refresh the status first."))
	}
	unlock, err := lockLinuxTrayOperation()
	if err != nil {
		return "", nil, err
	}
	defer unlock()
	a.update(func(s *linuxTraySnapshot) { s.Busy = true })
	defer a.update(func(s *linuxTraySnapshot) { s.Busy = false })
	ctx, cancel := context.WithTimeout(a.ctx, linuxPerformTimeout(action))
	defer cancel()
	if strings.HasPrefix(action, "pair-") {
		pair, err := a.controller.pairing(ctx, strings.TrimPrefix(action, "pair-"))
		if err != nil {
			return "", nil, err
		}
		return "", &pair, nil
	}
	if action == "refresh" {
		if err := a.readStatus(true); err != nil {
			return "", nil, err
		}
		return linuxText("状态已刷新", "Status refreshed"), nil, nil
	}
	output, err := a.controller.action(ctx, action)
	if action == "start" || action == "restart" || action == "stop" || strings.HasPrefix(action, "tailcat-") {
		a.readStatus(false)
	}
	return output, nil, err
}

func (a *linuxTrayApplication) showTerminal(action string) {
	if a.terminalOpener != nil {
		a.terminalOpener(action)
		return
	}
	if err := launchLinuxTerminal(a.controller.agentPath, action); err != nil {
		a.update(func(s *linuxTraySnapshot) { s.UIError = redactTrayText(err.Error()) })
		fmt.Fprintln(os.Stderr, redactTrayText(err.Error()))
	} else {
		a.update(func(s *linuxTraySnapshot) { s.UIError = "" })
	}
}
