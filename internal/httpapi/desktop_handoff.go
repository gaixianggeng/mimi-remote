package httpapi

import (
	"context"
	"crypto/rand"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

// The Mac app owns the preference and validates the running applications. The
// mobile client can neither specify a target nor learn a PID or command line.
const desktopHandoffPath = "/api/app-server/desktop-handoff"

type desktopControlFunc func(ctx context.Context, expectedInstance string) (state, instance string)

type desktopHandoffControl struct {
	run       desktopControlFunc
	mu        sync.Mutex
	pending   *desktopQuitConfirmation
	lastQuit  *desktopQuitConfirmation
	nextProbe time.Time
	nextCheck time.Time
}

type desktopQuitConfirmation struct {
	id, installationID, threadID, scopeID, cwd, instance string
	expires                                              time.Time
}

type desktopHandoffRequest struct {
	ThreadID       string `json:"thread_id"`
	Action         string `json:"action"`
	ConfirmationID string `json:"confirmation_id,omitempty"`
	Confirmed      bool   `json:"confirmed,omitempty"`
}

type desktopHandoffResponse struct {
	State          string `json:"state"`
	ConfirmationID string `json:"confirmation_id,omitempty"`
}

func (r *Router) supportsDesktopHandoff() bool {
	return r.desktopHandoff.run != nil && r.installationID != "" && r.cfg.Codex.IsEnabled() &&
		!r.cfg.DevInsecure && r.supportsCodexIdleRelease()
}

func (r *Router) controlDesktop(w http.ResponseWriter, req *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if req.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		writeError(w, http.StatusMethodNotAllowed, "需要 POST 请求")
		return
	}
	if !r.supportsDesktopHandoff() {
		writeError(w, http.StatusForbidden, "当前电脑未提供桌面接管")
		return
	}
	var in desktopHandoffRequest
	if !decodeJSONRequest(w, req, &in) {
		return
	}
	prepare := in.Action == "prepare" && !in.Confirmed && in.ConfirmationID == ""
	quit := in.Action == "quit" && in.Confirmed && in.ConfirmationID != ""
	status := in.Action == "status" && !in.Confirmed && in.ConfirmationID != ""
	if (!prepare && !quit && !status) || in.ThreadID == "" || in.ThreadID != strings.TrimSpace(in.ThreadID) ||
		len(in.ThreadID) > 256 || strings.ContainsAny(in.ThreadID, "\x00\r\n") || len(in.ConfirmationID) > 64 {
		writeError(w, http.StatusBadRequest, "需要明确的会话与确认操作")
		return
	}
	// Never use a path or process supplied by the phone. Check the current
	// authorization again at confirmation, including revocations since preview.
	thread, ok := r.gatewayThread(appServerRuntimeCodexID, in.ThreadID)
	if !ok || gatewayThreadRejectsWrites(thread) || thread.cwdMissing {
		writeError(w, http.StatusForbidden, "请重新打开已授权的可写会话")
		return
	}
	scope, ok := r.gatewayScopeForPath(thread.cwd)
	if !ok || scope.id != thread.scopeID {
		writeError(w, http.StatusForbidden, "会话工作区未授权")
		return
	}
	control := &r.desktopHandoff
	if !control.mu.TryLock() {
		writeError(w, http.StatusConflict, "桌面接管请求正在处理")
		return
	}
	defer control.mu.Unlock()
	now := time.Now()
	expected := ""
	if prepare {
		if now.Before(control.nextProbe) {
			writeError(w, http.StatusTooManyRequests, "请稍后重新检查")
			return
		}
		control.nextProbe = now.Add(time.Second)
		control.pending = nil
	} else {
		p := control.pending
		if status {
			p = control.lastQuit
		}
		if p == nil || !now.Before(p.expires) || p.id != in.ConfirmationID || p.threadID != thread.id ||
			p.scopeID != scope.id || p.cwd != thread.cwd || p.installationID != r.installationID {
			writeJSON(w, http.StatusOK, desktopHandoffResponse{State: "expired"})
			return
		}
		if status {
			// A read must never mint or invalidate another device's confirmation.
			if now.Before(control.nextCheck) {
				writeError(w, http.StatusTooManyRequests, "请稍后重新检查")
				return
			}
			control.nextCheck = now.Add(time.Second)
		} else {
			// Consume before asking AppKit, including when the response is lost.
			control.pending = nil
			control.lastQuit = p
			control.nextCheck = time.Time{}
			expected = p.instance
		}
	}

	ctx, cancel := context.WithTimeout(req.Context(), 12*time.Second)
	defer cancel()
	state, instance := control.run(ctx, expected)
	result := desktopHandoffResponse{State: "unavailable"}
	switch state {
	case "ready":
		if instance == "" || len(instance) > 128 {
			break
		}
		if status {
			result.State = "waiting"
			if instance != control.lastQuit.instance {
				result.State = "changed"
				control.lastQuit = nil
			}
		} else if prepare {
			p := &desktopQuitConfirmation{
				id: rand.Text(), installationID: r.installationID, threadID: thread.id, cwd: thread.cwd,
				scopeID: scope.id, instance: instance, expires: time.Now().Add(90 * time.Second),
			}
			control.pending = p
			result = desktopHandoffResponse{State: state, ConfirmationID: p.id}
		}
	case "disabled", "not_running", "changed", "waiting", "refused", "unknown":
		result.State = state
	case "exited":
		if quit {
			result.State = state
		}
	}
	writeJSON(w, http.StatusOK, result)
}

// Only the updated Mac supervisor opts in to this entry point. It is a
// compatibility signal, not the authorization check. The signed helper checks
// both its parent and the local user's preference on every invocation.
func bundledDesktopControl() desktopControlFunc {
	if runtime.GOOS != "darwin" || os.Getenv("MIMI_MAC_DESKTOP_HANDOFF") != "1" {
		return nil
	}
	binary, err := os.Executable()
	if err != nil || !strings.HasSuffix(binary, ".app/Contents/Resources/agentd") {
		return nil
	}
	helper := filepath.Join(filepath.Dir(filepath.Dir(binary)), "MacOS", "Mimi Remote Mac")
	return func(ctx context.Context, expected string) (string, string) {
		input := "prepare"
		if expected != "" {
			input = "quit " + expected
		}
		cmd := exec.CommandContext(ctx, helper, "--codex-desktop-control")
		cmd.Dir = "/"
		cmd.Env = []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin"}
		cmd.Stdin = strings.NewReader(input + "\n")
		cmd.WaitDelay = time.Second
		out, err := cmd.Output()
		if err != nil || len(out) > 256 {
			if expected != "" {
				return "unknown", ""
			}
			return "unavailable", ""
		}
		state, instance, _ := strings.Cut(strings.TrimSpace(string(out)), " ")
		return state, instance
	}
}
