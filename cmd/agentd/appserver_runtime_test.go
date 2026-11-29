//go:build darwin || linux

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/appserver"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/config/configtest"
	"github.com/gaixianggeng/mimi-remote/internal/doctor"
	"github.com/gorilla/websocket"
)

func TestOptionalSSHRejectsUnsupportedRemoteBeforePublishingTransport(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "ssh"), []byte("#!/bin/sh\necho 'codex-cli 0.140.0'\n"), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	cfg := config.Config{AppServer: config.AppServerConfig{Transport: "ssh", SSHTarget: "fixture.invalid"}}
	upstream := startOptionalCodex(context.Background(), cfg, "")
	defer upstream.Shutdown()
	<-upstream.done
	if _, err := upstream.WebSocketURL(); err == nil {
		t.Fatal("published a transport for an unsupported remote Codex")
	}
}

func TestOptionalCodexShutdownWhileSSHHelperHoldsStderr(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("PATH", dir)
	cfg := config.Config{AppServer: config.AppServerConfig{Transport: "ssh", SSHTarget: "fixture.invalid"}}
	upstream := startOptionalCodex(t.Context(), cfg, "")
	defer upstream.Shutdown()
	<-upstream.done // first attempt fails because ssh is absent

	ssh := filepath.Join(dir, "ssh")
	if err := syscall.Mkfifo(ssh+".hold", 0600); err != nil {
		t.Fatal(err)
	}
	// Keep the FIFO open until the assertions finish. Closing it lets the
	// helper's read see EOF even if shutdown failed.
	hold, err := os.OpenFile(ssh+".hold", os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer hold.Close()
	const script = `#!/bin/sh
(
	echo ready > "$0.ready"
	read -r release
) < "$0.hold" >/dev/null &
wait
`
	if err := os.WriteFile(ssh, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	upstream.mu.Lock()
	upstream.retryAt = time.Now()
	upstream.mu.Unlock()
	if err := upstream.EnsureReady(t.Context()); !errors.Is(err, errCodexUnavailable) {
		t.Fatalf("readiness during retry = %v", err)
	}
	waitForFileContaining(t, ssh+".ready", "ready")
	stopped := make(chan struct{})
	go func() {
		upstream.Shutdown()
		close(stopped)
	}()
	select {
	case <-stopped:
	case <-time.After(7 * time.Second):
		t.Fatal("daemon shutdown blocked on the helper's stderr")
	}
	select {
	case <-upstream.done:
	default:
		t.Fatal("SSH retry is still waiting for the helper's stderr after shutdown")
	}
}

func TestSharedCodexHomeCannotStartAnUnmanagedResident(t *testing.T) {
	cfg := config.Config{
		Codex:     config.CodexConfig{Bin: "/must-not-execute-codex"},
		AppServer: config.AppServerConfig{Transport: "local", SharedCodexHome: t.TempDir()},
	}
	if _, err := prepareAgentAppServerRuntime(cfg); err == nil || !strings.Contains(err.Error(), "前门") {
		t.Fatalf("独立目录不能回退到默认 resident 或执行 Codex：%v", err)
	}
}

func TestLocalCodexUnavailablePreservesDiagnosticRuntime(t *testing.T) {
	// Unix socket 路径有长度限制，不能使用默认的长 macOS test temp 路径。
	home, err := os.MkdirTemp("/tmp", "mimi-runtime-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(home) })
	bin := filepath.Join(home, "codex")
	// The daemon cannot run this shim unless both discovery and startup
	// give /usr/bin/env the interpreter directory from codex.env.PATH.
	t.Setenv("AGENTD_CODEX_BIN", "")
	t.Setenv("PATH", t.TempDir())
	if err := os.WriteFile(bin, []byte("#!/usr/bin/env test-codex-interpreter\n"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, "test-codex-interpreter"), []byte("#!/bin/sh\nif [ \"$2\" = --version ]; then echo codex-cli 0.155.1; exit 0; fi\nexit 99\n"), 0700); err != nil {
		t.Fatal(err)
	}
	env := map[string]string{"CODEX_HOME": home, "PATH": home}
	socket, err := appserver.SharedLocalSocketPath(env)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(socket), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(socket, []byte("occupied"), 0600); err != nil {
		t.Fatal(err)
	}
	cfg := config.Config{Codex: config.CodexConfig{Bin: bin, Env: env}, AppServer: config.AppServerConfig{Transport: "local"}}
	if err := resolveLaunchCodex(context.Background(), &cfg); err != nil {
		t.Fatalf("discovery: %v", err)
	}
	if _, err := appserver.CheckLocalCodex(t.Context(), cfg.Codex.Bin, cfg.Codex.Env); err != nil {
		t.Fatalf("version check with codex.env.PATH: %v", err)
	}
	runtime, err := prepareAgentAppServerRuntime(cfg)
	if err != nil || runtime == nil || runtime.transport == nil {
		t.Fatalf("Codex 初始化故障不应阻止 agentd 提供诊断：runtime=%v err=%v", runtime, err)
	}
	t.Cleanup(func() { _ = runtime.shutdown() })
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := runtime.transport.EnsureReady(ctx); err == nil || !strings.Contains(err.Error(), "非 socket 文件占用") {
		t.Fatalf("应保留可诊断的 Socket 占用故障：%v", err)
	}
	if got, err := os.ReadFile(socket); err != nil || string(got) != "occupied" {
		t.Fatalf("初始化失败不能清除已有路径：%q %v", got, err)
	}
}

func TestLocalCodexRecoversAfterCLIInstall(t *testing.T) {
	isolateOnboardingCommandEnv(t)
	// Unix Socket 路径有长度限制，使用短临时目录模拟 Codex 安装。
	home, err := os.MkdirTemp("/tmp", "mimi-runtime-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(home) })
	bin := filepath.Join(home, "codex")
	env := map[string]string{"CODEX_HOME": home}
	address := unusedCoreTestAddress(t)
	const token = "fixture-core-bearer-0123456789"
	path := config.PlatformDefaultPath()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	raw, err := json.Marshal(map[string]any{
		"listen": address, "auth": map[string]string{"token": token},
		"app_server": map[string]string{"transport": "local"},
		"codex":      map[string]any{"enabled": true, "bin": bin, "env": env},
		"deepseek":   newHarnessCatalogFixture(t, replyHarnessCatalog),
		"network":    map[string]bool{"allow_tailscale": false, "allow_lan": false},
		"scan_roots": []string{root}, "browse_roots": []string{root},
	})
	if err != nil {
		t.Fatal(err)
	}
	configtest.CreatePrivateFile(t, path, raw)
	var daemonLog bytes.Buffer
	cmd := exec.Command(os.Args[0], "-test.run=^TestCoreServeHelper$")
	cmd.Env = append(os.Environ(), "MIMI_TEST_SERVE_CORE=1")
	cmd.Stdout, cmd.Stderr = &daemonLog, &daemonLog
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		if t.Failed() {
			t.Log(daemonLog.String())
		}
	})
	if err := waitForServiceReady(t.Context(), "http://"+address, token, version, 10*time.Second); err != nil {
		t.Fatalf("core readiness before CLI install: %v", err)
	}
	assertServeWithUnavailableCodex(t, address, token)
	serveLocalCodexFixture(t, env)
	script := "#!/bin/sh\n[ \"$1\" = --version ] || exit 1\necho checked > \"$0.checked\"\necho codex-cli " + appserver.MinimumCodexVersion + "\n"
	if err := os.WriteFile(bin, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	// 在发起新请求前确认同一 daemon 已主动重试 CLI 发现。
	waitForCodex(t, func() bool {
		data, _ := os.ReadFile(bin + ".checked")
		return strings.TrimSpace(string(data)) == "checked"
	})
	if err := waitForServiceCheck(t.Context(), "http://"+address+"/api/doctor", token, "doctor", 10*time.Second, func(body io.Reader) error {
		var result doctor.Results
		if err := json.NewDecoder(body).Decode(&result); err != nil {
			return err
		}
		for _, check := range result.Checks {
			if check.Name == "app-server-upstream" && check.OK {
				return nil
			}
		}
		return errors.New("Codex upstream check is still unavailable")
	}); err != nil {
		t.Fatal(err)
	}
	dialer := websocket.Dialer{HandshakeTimeout: 5 * time.Second}
	conn, resp, err := dialer.DialContext(t.Context(), "ws://"+address+"/api/app-server/ws", http.Header{"Authorization": {"Bearer " + token}})
	if err != nil {
		if resp != nil {
			_ = resp.Body.Close()
		}
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	if err := conn.WriteJSON(map[string]any{"id": 42, "method": "initialize", "params": map[string]any{
		"clientInfo": map[string]string{"name": "test", "version": "1"},
	}}); err != nil {
		t.Fatal(err)
	}
	var reply struct {
		ID     int
		Result struct{ UserAgent string }
	}
	if err := conn.ReadJSON(&reply); err != nil || reply.ID != 42 || reply.Result.UserAgent != "codex-fixture" {
		t.Fatalf("gateway initialize: %+v, %v", reply, err)
	}
}

func serveLocalCodexFixture(t *testing.T, env map[string]string) {
	t.Helper()
	socket, err := appserver.SharedLocalSocketPath(env)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(socket), 0700); err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	upgrader := websocket.Upgrader{}
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		conn, err := upgrader.Upgrade(w, req, nil)
		if err != nil {
			return
		}
		defer conn.Close()
		for {
			var frame struct {
				ID     json.RawMessage
				Method string
			}
			if conn.ReadJSON(&frame) != nil {
				return
			}
			var result map[string]any
			switch frame.Method {
			case "initialize":
				result = map[string]any{"userAgent": "codex-fixture"}
			case "command/exec": // macOS 还会探测同一 Unix peer 的登录会话。
				result = map[string]any{"exitCode": 0, "stdout": "Aqua", "stderr": ""}
			default:
				continue
			}
			if conn.WriteJSON(map[string]any{"id": frame.ID, "result": result}) != nil {
				return
			}
		}
	})}
	t.Cleanup(func() {
		_ = server.Close()
		_ = listener.Close()
	})
	go server.Serve(listener)
}
