package httpapi

import (
	"bufio"
	"context"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/cliinspect"
)

// The adapter and Pi both run as the host user. Only the adapter, never a
// WebSocket request, selects a Pi executable or a native transcript file.
func (r *Router) piCommands() (adapter, pi string) {
	if !r.cfg.Pi.Enabled || runtime.GOOS == "windows" {
		return "", ""
	}
	adapter, adapterErr := exec.LookPath(firstNonEmpty(strings.TrimSpace(r.cfg.Pi.AdapterBin), "mimi-pi-adapter"))
	pi, piErr := exec.LookPath(firstNonEmpty(strings.TrimSpace(r.cfg.Pi.Bin), "pi"))
	// The adapter spawns Pi with the project's cwd. Never resolve a relative
	// executable against that directory.
	if adapterErr != nil || piErr != nil || !filepath.IsAbs(adapter) || !filepath.IsAbs(pi) {
		return "", ""
	}
	return adapter, pi
}

func (r *Router) probePiRuntime(ctx context.Context) runtimeAccountStatus {
	status := runtimeAccountStatus{ID: appServerRuntimePiID, Title: "Pi", Enabled: r.cfg.Pi.Enabled,
		State: runtimeStateUnavailable, Reason: "adapter_unavailable", LoginCommand: "pi"}
	adapter, pi := r.piCommands()
	if adapter == "" || pi == "" {
		return status
	}
	out, err := cliinspect.Stdout(ctx, adapter, os.Environ(), "--pi", pi, "--check")
	if result := strings.TrimSpace(string(out)); result == "socket_path_too_long" {
		status.Reason = result
	} else if err == nil && result == "ready" {
		status.State, status.Reason = runtimeStateAvailable, "ready"
	}
	return status
}

func (r *Router) piChannelConfig(req *http.Request) appServerChannel {
	spec := appServerRuntimeSpecs[appServerRuntimePiID]
	bridge := &appServerBridgeMetadata{Name: "mimi-pi-adapter", Status: "ready", Healthy: true}
	if r.piAdapter == nil || r.piAdapter.runningSince() == nil {
		ctx, cancel := context.WithTimeout(req.Context(), 4*time.Second)
		defer cancel()
		probe := r.probePiRuntime(ctx)
		if probe.State != runtimeStateAvailable {
			bridge.Healthy, bridge.Status = false, probe.Reason
			bridge.Fix = "请检查电脑上的 Pi 1.10+、Node.js 和 mimi-pi-adapter，以及 pi.bin 与 pi.adapter_bin"
			if probe.Reason == "socket_path_too_long" {
				bridge.Fix = "Pi 的本地连接路径过长，请确保 Pi 与 Mimi 使用同一较短的用户主目录"
			}
		}
	}
	return appServerChannel{
		ID: spec.ID, RuntimeID: spec.ID, Provider: spec.ID, Title: "Pi", Type: "pi_rpc_adapter",
		Protocol: "app_server_jsonrpc_stdio_v1", Enabled: true, Experimental: spec.Experimental,
		GatewayWSURL: r.appServerGatewayURLForRuntime(req, spec.ID), GatewayAvailable: bridge.Healthy,
		Bridge: bridge, Methods: appServerAllowedMethodListForRuntime(spec.ID),
		Capabilities: spec.Capabilities, Policy: spec.Policy, Lifecycle: "per_connection",
	}
}

func (r *Router) appServerPiGatewayWS(w http.ResponseWriter, req *http.Request) {
	adapter, pi := r.piCommands()
	if adapter == "" || pi == "" {
		writeError(w, http.StatusServiceUnavailable, "Pi 未启用或未安装")
		return
	}
	client, err := r.upgrader.Upgrade(w, req, nil)
	if err != nil {
		return
	}
	defer client.Close()
	key := claudeGatewaySessionKey(req)
	if key == "" {
		writeGatewayRuntimeError(client, "PI_SESSION_REQUIRED", "Pi 需要连接标识")
		return
	}
	if _, err := r.piAdapter.ensure(adapter, []string{"--pi", pi}, nil); err != nil {
		writeGatewayRuntimeError(client, "PI_UNAVAILABLE", "无法启动 Pi 适配器")
		return
	}
	upstream, epoch, err := r.piAdapter.dial()
	if err != nil {
		writeGatewayRuntimeError(client, "PI_UNAVAILABLE", "无法连接 Pi 适配器")
		return
	}
	defer upstream.Close()
	var upstreamMu, clientMu sync.Mutex
	reader := bufio.NewReaderSize(upstream, 64*1024)
	cursor, ok := claudeGatewayLastSeen(req)
	// Serialize named attach. Retire the old WebSocket only after the new
	// reader owns the adapter session. Pi itself survives both connections.
	r.piMu.Lock()
	previous := r.piClients[key]
	if previous == nil && len(r.piClients) >= 4 {
		r.piMu.Unlock()
		writeGatewayRuntimeError(client, "PI_LIMIT", "Pi 连接数已达上限")
		return
	}
	_ = upstream.SetDeadline(time.Now().Add(3 * time.Second))
	attached, err := r.piAdapter.attachSession(reader, upstream, &upstreamMu, key, cursor, ok)
	_ = upstream.SetDeadline(time.Time{})
	if err == nil {
		r.piClients[key] = client
	}
	r.piMu.Unlock()
	if err != nil {
		writeGatewayRuntimeError(client, "PI_UNAVAILABLE", "Pi 会话重连失败")
		return
	}
	if previous != nil {
		_ = previous.Close()
	}
	defer func() {
		r.piMu.Lock()
		if r.piClients[key] == client {
			delete(r.piClients, key)
		}
		r.piMu.Unlock()
	}()
	if attached.resetClientCursor {
		if err := client.WriteJSON(map[string]any{"jsonrpc": "2.0", "method": claudeReplayCursorResetMethod, "params": map[string]int{"sequence": 0}}); err != nil {
			return
		}
	}
	ctx, cancel := context.WithCancel(req.Context())
	defer cancel()
	defer r.trackConnectedClient(req, appServerRuntimePiID)()
	configureGatewayReadConn(client)
	policy := newAppServerGatewayPolicy(r, appServerRuntimePiID)
	defer policy.close()
	monitor := r.monitor.startGatewayConnection(requestRemoteHost(req), req.Host, "pi", 0)
	done := make(chan string, 3)
	go func() {
		done <- copyClientFramesToClaudeBridge(client, upstream, &clientMu, &upstreamMu, policy, monitor)
	}()
	go func() {
		done <- copyClaudeBridgeFrames(ctx, reader, client, &clientMu, policy, monitor, r.piAdapter, key, epoch, nil)
	}()
	go func() {
		pingClientGateway(ctx, client, &clientMu)
		done <- "ping_failed_or_context_done"
	}()
	reason := <-done
	cancel()
	_ = client.Close()
	_ = upstream.Close()
	<-done
	<-done
	if monitor != nil {
		monitor.finish(reason)
	}
}
