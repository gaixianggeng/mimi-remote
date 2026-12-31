package httpapi

import (
	"net/http"
	"strings"

	"github.com/gaixianggeng/mimi-remote/internal/appserver"
	"github.com/gaixianggeng/mimi-remote/internal/setup"
)

func (r *Router) preflightHost(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	if !isLoopbackPairingRequest(req) || req.Header.Get("Origin") != "" {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	appliedGeneration := ""
	if r.pairingGeneration != nil {
		// 复用与 /api/local/pair/issue 同一套已应用代次检查（含内存热生效的 Tailcat 配置），
		// 让配对前提检查与真实票据签发门禁保持一致。
		appliedGeneration = r.currentPairingGeneration(req.Context())
	}
	accounts := r.runtimeStatus.preflightAccounts()
	if r.cfg.Codex.IsEnabled() && strings.EqualFold(strings.TrimSpace(r.cfg.AppServer.Transport), "local") {
		if err := r.codexSharedLocalSocketSafetyErr(); err != nil {
			accounts["codex"] = "upstream_unavailable"
		}
	}
	h := setup.PreflightHost{Generation: r.cfg.SourceGeneration(), AppliedGeneration: &appliedGeneration, Version: r.version, Ready: r.doctor.RunReadiness(req.Context()).OK,
		Assistants: map[string]bool{
			"codex": r.cfg.Codex.IsEnabled(), "claude": r.cfg.Claude.Enabled, "agy": r.cfg.Agy.Enabled,
			"deepseek": r.cfg.DeepSeek.Enabled, appServerRuntimePiID: r.cfg.Pi.Enabled,
		},
		Networks: map[string]bool{"tailscale": r.cfg.TailscaleAccessEnabled(), "lan": r.cfg.LANAccessEnabled(), "tailcat": r.cfg.Tailcat.Enabled},
		Accounts: accounts, FolderDenied: r.doctor.CachedFolderDenied()}
	if r.lanPolicyDiagnostic != nil {
		code := r.lanPolicyDiagnostic()
		h.LANPolicyCode = &code
	}
	if s, ok := r.tailcat.(*tailcatSidecarSupervisor); ok && s.mu.TryLock() {
		h.Networks["tailcat"] = s.config.Enabled
		h.TailcatRunning = s.config.Enabled && s.cmd != nil && !s.starting && !s.closing && s.stoppingCmd == nil && !s.readyAt.IsZero()
		s.mu.Unlock()
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, h)
}

func (r *Router) codexSharedLocalSocketSafetyErr() error {
	if r.sharedLocalSocketSafety != nil {
		return r.sharedLocalSocketSafety()
	}
	if transport, ok := r.appServerSSH.(*appserver.SharedLocalTransport); ok && transport != nil {
		return transport.SocketSafetyError()
	}
	home, ok := r.cfg.EffectiveLocalCodexHome()
	if !ok {
		return nil
	}
	return appserver.CheckSharedLocalCodexHomeSafety(home)
}

// Reading the existing generation must never schedule a refresh, even on miss.
func (c *runtimeStatusSnapshotCache) preflightAccounts() map[string]string {
	accounts := map[string]string{}
	if c == nil {
		return accounts
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed || !c.hasResult || c.snapshot.CheckedAt == nil {
		return accounts
	}
	age := c.now().Sub(*c.snapshot.CheckedAt)
	ttl := c.successTTL
	if runtimeStatusHasFailure(c.snapshot) {
		ttl = c.failureTTL
	}
	if age < 0 || age >= ttl {
		return accounts
	}
	for _, s := range c.snapshot.Runtimes {
		switch {
		case s.ID == appServerRuntimePiID:
			if s.Enabled && (s.State == runtimeStateConnected || s.State == runtimeStateAvailable && s.Reason == "ready") {
				accounts[s.ID] = "connected"
			}
		case s.ID == "codex" && s.State == runtimeStateUnavailable && (s.Reason == "upstream_unavailable" || s.Reason == "shared_local_session_unavailable"):
			accounts[s.ID] = "upstream_unavailable"
		case s.State == runtimeStateSignedOut:
			accounts[s.ID] = "signed_out"
		case s.ID == "codex" && s.State == runtimeStateAvailable && s.AuthMode == "api_key" &&
			s.Reason == setup.PreflightCodexAPIKeyUnverified:
			accounts[s.ID] = setup.PreflightCodexAPIKeyUnverified
		case s.State == runtimeStateConnected || s.State == runtimeStateAvailable && (s.ID == "deepseek" && s.Reason == "ready" || s.ID == "agy" && (s.Reason == "" || s.Reason == "quota_refresh_in_progress")):
			accounts[s.ID] = "connected"
		case s.ID == "deepseek" && s.Reason == "models_unavailable":
			accounts[s.ID] = "no_models"
		case s.ID == "deepseek" && s.Reason == "credentials_unavailable":
			accounts[s.ID] = "auth_failed"
		}
	}
	return accounts
}
