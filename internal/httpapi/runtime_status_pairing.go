package httpapi

import (
	"context"
	"encoding/json"
	"strings"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/cliinspect"
	"github.com/gaixianggeng/mimi-remote/internal/setup"
)

const (
	pairingEvidenceTTL    = 15 * time.Second
	pairingRefreshTimeout = 20 * time.Second
)

type pairingProbeMode int

const (
	explicitPairing pairingProbeMode = iota
	passivePairing
)

// Pairing joins a probe already in flight. The menu's manual Refresh requests
// a subsequent generation, which can exceed the entire pairing budget.
func (c *runtimeStatusSnapshotCache) pairingSnapshot(ctx context.Context, generation string, mode pairingProbeMode) runtimeStatusResponse {
	c.mu.Lock()
	defer c.mu.Unlock()
	for generation != "" && !c.closed && ctx.Err() == nil {
		if generation == c.pairingGeneration {
			snapshot, fresh := c.freshPairingSnapshotLocked()
			if fresh && !c.needsExplicitRefresh(mode, snapshot) {
				return snapshot
			}
		}
		if !c.refreshing {
			// This cache has one in-flight refresh. Never relabel an active
			// probe or its evidence when another configuration becomes live.
			c.hasResult = false
			c.pairingGeneration = generation
			c.pairingMode = mode
			probe := c.probe
			if mode == passivePairing {
				probe = c.passivePairingProbe
			}
			c.startProbeLocked(probe)
		}
		joined := c.pairingGeneration == generation
		target := c.refreshGen
		done := c.refreshDoneLocked(target)
		c.mu.Unlock()
		select {
		case <-ctx.Done():
		case <-done:
		}
		c.mu.Lock()
		// Once another generation has become live, a waiter for the superseded
		// generation must not start another probe or overwrite current evidence.
		if joined && c.pairingGeneration != generation {
			return runtimeStatusResponse{}
		}
		// A waiter for another generation may start or join its refresh using
		// the time remaining from its original 20-second budget.
		if !joined || (c.refreshing && c.refreshGen != target) {
			continue
		}
		if c.closed || ctx.Err() != nil || c.publishedGen < target || c.pairingGeneration != generation {
			return runtimeStatusResponse{}
		}
		snapshot, fresh := c.freshPairingSnapshotLocked()
		if fresh && c.needsExplicitRefresh(mode, snapshot) {
			continue
		}
		return snapshot
	}
	return runtimeStatusResponse{}
}

// An explicit action can start an adapter that passive discovery found offline.
func (c *runtimeStatusSnapshotCache) needsExplicitRefresh(mode pairingProbeMode, snapshot runtimeStatusResponse) bool {
	return mode == explicitPairing && c.pairingMode == passivePairing && len(snapshot.Runtimes) == 0
}

func (c *runtimeStatusSnapshotCache) freshPairingSnapshotLocked() (runtimeStatusResponse, bool) {
	if c.hasResult && c.snapshot.CheckedAt != nil {
		age := c.now().Sub(*c.snapshot.CheckedAt)
		if age >= 0 && age <= pairingEvidenceTTL {
			return c.snapshot, true
		}
	}
	return runtimeStatusResponse{}, false
}

func (c *runtimeStatusSnapshotCache) freshPairingSnapshotFor(generation string) (runtimeStatusResponse, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	snapshot, fresh := c.freshPairingSnapshotLocked()
	if c.closed || c.pairingGeneration != generation || !fresh || len(snapshot.Runtimes) == 0 {
		return runtimeStatusResponse{}, false
	}
	return snapshot, true
}

func (c *runtimeStatusSnapshotCache) invalidatePairingSnapshot(generation string, checkedAt *time.Time) {
	if c == nil || checkedAt == nil {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.pairingGeneration == generation && c.hasResult && c.snapshot.CheckedAt != nil && c.snapshot.CheckedAt.Equal(*checkedAt) {
		c.hasResult = false
	}
}

func (c *runtimeStatusSnapshotCache) stillFreshForPairing(generation string) bool {
	_, ok := c.freshPairingSnapshotFor(generation)
	return ok
}

func (r *Router) pairingAgySnapshotValid(row runtimeAccountStatus) bool {
	if row.ID != appServerRuntimeAgyID {
		return true
	}
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if r.agyAuth.suspended || r.agyAuth.syncPending {
		return false
	}
	if row.agyGeneration != 0 && row.agyGeneration != r.agyAuth.generation {
		return false
	}
	return true
}

func (r *Router) pairingSnapshotHasUsableAssistant(snapshot runtimeStatusResponse) (usable bool, staleAgy bool) {
	for _, row := range snapshot.Runtimes {
		if !row.Enabled || row.State != runtimeStateAvailable || !r.pairingAssistantEnabled(row.ID) {
			continue
		}
		if !r.pairingAgySnapshotValid(row) {
			staleAgy = true
			continue
		}
		return true, false
	}
	return false, staleAgy
}

func (r *Router) pairingAssistantStillFresh(generation string) bool {
	if r.pairingStatus == nil {
		return false
	}
	snapshot, ok := r.pairingStatus.freshPairingSnapshotFor(generation)
	if !ok {
		return false
	}
	usable, _ := r.pairingSnapshotHasUsableAssistant(snapshot)
	return usable
}

func (r *Router) pairingAgyNegSnapshotStale(snapshot runtimeStatusResponse) bool {
	if !r.cfg.Agy.Enabled || len(snapshot.Runtimes) > 0 || snapshot.agyGeneration == 0 {
		return false
	}
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	return !r.agyAuth.suspended && r.agyAuth.generation != snapshot.agyGeneration
}

func (r *Router) checkPairingAssistant(ctx context.Context, generation string, mode pairingProbeMode) *tailcatActionFailure {
	if r.pairingStatus == nil || !r.cfg.HasEnabledAgent() {
		return pairingFailure("no_enabled_assistant", "assistant_any")
	}
	ctx, cancel := context.WithTimeout(ctx, pairingRefreshTimeout)
	defer cancel()
	snapshot := r.pairingStatus.pairingSnapshot(ctx, generation, mode)
	if ctx.Err() != nil || snapshot.CheckedAt == nil {
		return pairingFailure("probe_timeout", "assistant_any")
	}
	usable, staleAgy := r.pairingSnapshotHasUsableAssistant(snapshot)
	if usable {
		return nil
	}
	if staleAgy || r.pairingAgyNegSnapshotStale(snapshot) {
		// 快照生成后若 agy 收到停用信号或切换了代次，必须作废旧快照并重新复核。
		r.pairingStatus.invalidatePairingSnapshot(generation, snapshot.CheckedAt)
		snapshot = r.pairingStatus.pairingSnapshot(ctx, generation, mode)
		if ctx.Err() != nil || snapshot.CheckedAt == nil {
			return pairingFailure("probe_timeout", "assistant_any")
		}
		if usable, _ := r.pairingSnapshotHasUsableAssistant(snapshot); usable {
			return nil
		}
	}
	return pairingFailure("no_enabled_assistant", "assistant_any")
}

func (r *Router) pairingAssistantEnabled(id string) bool {
	switch id {
	case "codex":
		return r.cfg.Codex.IsEnabled()
	case "claude":
		return r.cfg.Claude.Enabled
	case "agy":
		return r.cfg.Agy.Enabled
	case appServerRuntimePiID:
		return r.cfg.Pi.Enabled
	case "deepseek":
		return r.cfg.DeepSeek.Enabled
	}
	return false
}

// Publish the first usable assistant as soon as its account and handshake are
// known. Waiting for a slow sibling could age an otherwise current observation.
func (r *Router) refreshPairingAssistants(ctx context.Context, mode pairingProbeMode) runtimeStatusResponse {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	probes := [...]struct {
		id      string
		timeout time.Duration
		run     func(context.Context, pairingProbeMode, *runtimeAccountStatus) bool
	}{
		{"codex", codexRuntimeProbeTimeout, func(ctx context.Context, mode pairingProbeMode, _ *runtimeAccountStatus) bool {
			return r.pairingCodex(ctx, mode)
		}},
		{"claude", 8 * time.Second, func(ctx context.Context, mode pairingProbeMode, _ *runtimeAccountStatus) bool {
			return r.pairingClaude(ctx, mode)
		}},
		{"agy", pairingRefreshTimeout, r.pairingAgyStatus},
		{"deepseek", 4 * time.Second, func(ctx context.Context, mode pairingProbeMode, _ *runtimeAccountStatus) bool {
			return r.pairingDeepSeek(ctx, mode)
		}},
		{appServerRuntimePiID, 4 * time.Second, func(ctx context.Context, _ pairingProbeMode, _ *runtimeAccountStatus) bool {
			return r.probePiRuntime(ctx).State == runtimeStateAvailable
		}},
	}
	results := make(chan runtimeAccountStatus, len(probes))
	pending := 0
	timedOut := false
	for i, probe := range probes {
		if !r.pairingAssistantEnabled(probe.id) {
			continue
		}
		slot := &r.pairingWorkers.slots[i]
		if !slot.TryLock() {
			timedOut = true
			continue
		}
		pending++
		r.pairingWorkers.wg.Go(func() {
			probeCtx, stop := context.WithTimeout(ctx, probe.timeout)
			status := runtimeAccountStatus{ID: probe.id, Enabled: true, State: runtimeStateUnavailable}
			if probe.run(probeCtx, mode, &status) && probeCtx.Err() == nil {
				status.State = runtimeStateAvailable
			} else if probeCtx.Err() != nil {
				status.Reason = "probe_timeout"
			}
			stop()
			slot.Unlock()
			results <- status
		})
	}
	for ; pending > 0; pending-- {
		select {
		case <-ctx.Done():
			return runtimeStatusResponse{}
		case row := <-results:
			timedOut = timedOut || row.Reason == "probe_timeout"
			if row.State == runtimeStateAvailable {
				now := time.Now().UTC()
				return runtimeStatusResponse{CheckedAt: &now, Runtimes: []runtimeAccountStatus{row}}
			}
		}
	}
	if timedOut {
		return runtimeStatusResponse{}
	}
	var agyGen uint64
	if r.cfg.Agy.Enabled {
		r.agyMu.Lock()
		agyGen = r.agyAuth.generation
		r.agyMu.Unlock()
	}
	now := time.Now().UTC()
	return runtimeStatusResponse{CheckedAt: &now, agyGeneration: agyGen}
}

func (r *Router) pairingCodex(ctx context.Context, mode pairingProbeMode) bool {
	// A local or SSH connection can activate the Mac launchd front door.
	// Discovery can reuse an account observed by a host status request.
	if mode == passivePairing && !strings.EqualFold(r.cfg.AppServer.Transport, "ws") {
		return false
	}
	status := r.readCodexRuntime(ctx, false)
	if mode == explicitPairing && status.Reason == "upstream_unavailable" && ctx.Err() == nil && r.appServerSSH != nil {
		if r.appServerSSH.EnsureReady(ctx) == nil {
			status = r.readCodexRuntime(ctx, false)
		}
	}
	return codexPairingAccount(status)
}

func codexPairingAccount(status runtimeAccountStatus) bool {
	// A supported account selected by the running upstream is sufficient.
	// Spend-based provider accounts do not have a non-billable turn probe.
	return status.Version != "" && (status.State == runtimeStateConnected || status.State == runtimeStateAvailable &&
		(status.AuthMode == "api_key" || status.AuthMode == "bedrock"))
}

// Publish the account observation before the optional quota request. A passive
// discovery request may use it for 15 seconds without dialing an activation socket.
func (c *runtimeStatusSnapshotCache) observeCodexAccount(generation string, status runtimeAccountStatus) {
	if c == nil || generation == "" {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed || c.refreshing || (c.pairingGeneration != "" && c.pairingGeneration != generation) {
		return
	}
	if !codexPairingAccount(status) {
		if len(c.snapshot.Runtimes) == 1 && c.snapshot.Runtimes[0].ID == "codex" {
			c.hasResult = false
		}
		return
	}
	now := c.now()
	c.snapshot = runtimeStatusResponse{CheckedAt: &now, Runtimes: []runtimeAccountStatus{{ID: "codex", Enabled: true, State: runtimeStateAvailable}}}
	c.pairingGeneration, c.hasResult = generation, true
}

func (r *Router) pairingDeepSeek(ctx context.Context, _ pairingProbeMode) bool {
	status := r.readDeepSeekRuntime(ctx, false)
	return status.State == runtimeStateAvailable && status.Reason == "ready"
}

func (r *Router) pairingClaude(ctx context.Context, mode pairingProbeMode) bool {
	if mode == passivePairing && r.claudeBridge.runningSince() == nil {
		return false
	}
	r.refreshClaudeBridgeProbeIfStale()
	probe := r.claudeBridgeProbe()
	env := probe.launchEnv(r.cfg.Claude)
	if !probe.Healthy || probe.cliPath == "" || !r.pairingAdapterHandshake(ctx, mode, r.claudeBridge, probe.Path, r.cfg.Claude.Args, env, nil) {
		return false
	}
	// Supported Claude authentication is reported by the selected CLI in the
	// bridge environment. Quota and the bridge's account/read stub are unrelated.
	raw, err := cliinspect.Stdout(ctx, probe.cliPath, buildClaudeBridgeEnv(env), "auth", "status")
	var account struct {
		LoggedIn bool `json:"loggedIn"`
	}
	return err == nil && json.Unmarshal(raw, &account) == nil && account.LoggedIn
}

func (r *Router) pairingAgyProbeCurrent(probe agyAdapterProbe) bool {
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if r.agyAuth.suspended || r.agyAuth.syncPending {
		return false
	}
	if probe.account != (agyAccountKey{}) && r.agyAuth.account != probe.account {
		return false
	}
	if probe.generation != 0 && r.agyAuth.generation != probe.generation {
		return false
	}
	return true
}

func (r *Router) pairingAgyStatus(ctx context.Context, mode pairingProbeMode, status *runtimeAccountStatus) bool {
	if mode == passivePairing && r.agyAdapter.runningSince() == nil {
		return false
	}
	probe := r.currentAgyAdapterProbeFor(ctx, setup.NewRuntimeDiscovery(), agyProbePairing)
	if !probe.Healthy || !r.pairingAgyProbeCurrent(probe) || ctx.Err() != nil {
		return false
	}
	if _, err := r.ensureAgyAdapterFor(probe.Path, probe, mode == explicitPairing); err != nil ||
		!r.pairingAdapterInitialize(ctx, r.agyAdapter) {
		return false
	}
	if !r.pairingAgyProbeCurrent(probe) {
		return false
	}
	if status != nil {
		status.agyGeneration = probe.generation
	}
	return true
}

func (r *Router) pairingAgy(ctx context.Context, mode pairingProbeMode) bool {
	return r.pairingAgyStatus(ctx, mode, nil)
}

func (r *Router) pairingAdapterHandshake(ctx context.Context, mode pairingProbeMode, supervisor *claudeBridgeSupervisor, path string, args []string, env map[string]string, consume func(string) bool) bool {
	if supervisor == nil || ctx.Err() != nil {
		return false
	}
	if _, err := supervisor.ensureWithStderr(path, args, env, mode == explicitPairing, consume); err != nil || ctx.Err() != nil {
		return false
	}
	return r.pairingAdapterInitialize(ctx, supervisor)
}

func (r *Router) pairingAdapterInitialize(ctx context.Context, supervisor *claudeBridgeSupervisor) bool {
	if ctx.Err() != nil {
		return false
	}
	rpc, err := dialResidentAdapterRPC(ctx, supervisor, "pairing")
	if err != nil {
		return false
	}
	defer rpc.close()
	userAgent, err := rpc.initializeClient(ctx, "mimi_remote_pairing", "Mimi Remote Pairing", r.version)
	return err == nil && userAgent != ""
}
