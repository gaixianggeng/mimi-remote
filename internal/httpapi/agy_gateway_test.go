package httpapi

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
	runtimebudget "github.com/gaixianggeng/mimi-remote/internal/runtimestatus"
	"github.com/gaixianggeng/mimi-remote/internal/setup"
)

func TestAgyRuntimeNormalizationAndChannelDeclaration(t *testing.T) {
	for _, alias := range []string{"agy", "antigravity", "antigravity-cli", "agy-cli"} {
		if got := normalizeAppServerRuntimeID(alias); got != appServerRuntimeAgyID {
			t.Fatalf("normalizeAppServerRuntimeID(%q) = %q, want %q", alias, got, appServerRuntimeAgyID)
		}
	}
	if !appServerRuntimeUsesAdapterSandbox(appServerRuntimeAgyID) {
		t.Fatalf("expected agy to use adapter sandbox")
	}

	policy, reviewer := sanitizedGatewayApproval(map[string]any{
		"approvalPolicy":    "on-request",
		"approvalsReviewer": "accept_edits",
	}, true, false)
	if policy != "on-request" || reviewer != "accept_edits" {
		t.Fatalf("expected accept_edits reviewer to pass sanitization, got %s/%s", policy, reviewer)
	}

	fakeAgyBin, err := os.Executable()
	if err != nil {
		t.Fatalf("resolve test executable: %v", err)
	}
	router := &Router{
		cfg: config.Config{
			Listen: "127.0.0.1:8787",
			Agy: config.AgyConfig{
				Enabled:               true,
				AdapterBin:            "mimi-agy-adapter",
				MaxConcurrentSessions: 3,
				Env: map[string]string{
					agybridge.AgyBinaryEnvKey: fakeAgyBin,
				},
			},
		},
		agyAdapter: newAgyAdapterSupervisor(),
	}
	router.setAgyAdapterProbe(agyAdapterProbe{
		Status:    "ready",
		Path:      "/opt/mimi/mimi-agy-adapter",
		Version:   "0.1.0",
		Healthy:   true,
		CheckedAt: time.Now().UTC(),
		Capabilities: &agybridge.AdapterCapabilities{
			Name:       "mimi-agy-adapter",
			Version:    "0.1.0",
			Methods:    []string{"initialize", "thread/list", "thread/start", "turn/start", "model/list", "slashCommand/list", "thread/name/set"},
			FullAccess: true,
		},
	})

	req := httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil)
	ch := router.agyChannelConfig(req)
	if ch.ID != "agy" || ch.Provider != "agy" || ch.Title != "Antigravity" || !ch.GatewayAvailable {
		t.Fatalf("unexpected agy channel metadata: %+v", ch)
	}
	if !ch.Capabilities.Rename {
		t.Fatalf("expected Rename capability on agy channel")
	}
	hasDangerFullAccess := false
	for _, mode := range ch.Policy.SandboxModes {
		if mode == "danger-full-access" {
			hasDangerFullAccess = true
		}
	}
	if !hasDangerFullAccess {
		t.Fatalf("expected danger-full-access in SandboxModes: %+v", ch.Policy.SandboxModes)
	}
}

func writeFakeAgyAdapterScript(t *testing.T, dir string) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires unix")
	}
	scriptPath := filepath.Join(dir, "mimi-agy-adapter")
	script := `#!/bin/sh
case "$1" in
  --version)
    echo "mimi-agy-adapter 0.1.0"
    ;;
  --capabilities)
    echo '{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize","thread/list","thread/start","turn/start","model/list"],"fullAccess":true,"agy":{"minimumVersion":"1.5.0"}}'
    ;;
  *)
    exit 1
    ;;
esac
`
	if err := os.WriteFile(scriptPath, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake adapter: %v", err)
	}
	return scriptPath
}

func TestB13AgyProbeRevokesGatewayAvailabilityWhenCLIMissing(t *testing.T) {
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	missingAgy := filepath.Join(dir, "deleted-agy")

	router := &Router{
		cfg: config.Config{
			Listen: "127.0.0.1:8787",
			Agy: config.AgyConfig{
				Enabled:    true,
				AdapterBin: adapterPath,
				Env: map[string]string{
					"PATH":                    dir,
					agybridge.AgyBinaryEnvKey: missingAgy,
				},
			},
		},
		agyAdapter: newAgyAdapterSupervisor(),
	}

	probe := router.refreshAgyAdapterProbe()
	if probe.Healthy || probe.Status != "agy_missing" || probe.Error == "" {
		t.Fatalf("expected agy_missing unhealthy probe, got %+v", probe)
	}

	req := httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil)
	ch := router.agyChannelConfig(req)
	if ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Healthy || ch.Bridge.Status != "agy_missing" {
		t.Fatalf("expected channel gateway_available=false and bridge.status=agy_missing, got %+v", ch)
	}

	runtimeStatus := router.probeAgyRuntime(context.Background())
	if runtimeStatus.State != runtimeStateUnavailable || runtimeStatus.Reason != "agy_missing" {
		t.Fatalf("expected runtime status unavailable/agy_missing, got %+v", runtimeStatus)
	}

	// Restoring the agy binary recovers channel availability on next probe.
	fakeAgy := "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"1.5.13\"; exit 0; fi\nexit 0\n"
	if err := os.WriteFile(missingAgy, []byte(fakeAgy), 0o755); err != nil {
		t.Fatalf("write fake agy: %v", err)
	}
	recovered := router.refreshAgyAdapterProbe()
	if !recovered.Healthy || recovered.Status != "ready" {
		t.Fatalf("expected ready probe after restoring agy binary, got %+v", recovered)
	}
}

func TestB11AgyProbeMarksSignedOutUnavailableAndRecoversAfterLogin(t *testing.T) {
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	signedOutScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.13"; exit 0; fi
if [ "$1" = "models" ]; then echo "Error: Please sign in to view available models." >&2; exit 1; fi
exit 0
`
	if err := os.WriteFile(agyPath, []byte(signedOutScript), 0o755); err != nil {
		t.Fatalf("write signed-out agy: %v", err)
	}

	router := &Router{
		cfg: config.Config{
			Listen: "127.0.0.1:8787",
			Agy: config.AgyConfig{
				Enabled:    true,
				AdapterBin: adapterPath,
				Env: map[string]string{
					"PATH":                    dir,
					agybridge.AgyBinaryEnvKey: agyPath,
				},
			},
		},
		agyAdapter: newAgyAdapterSupervisor(),
	}

	probe := router.refreshAgyAdapterProbe()
	if probe.Healthy || probe.Status != "agy_signed_out" || probe.Error == "" {
		t.Fatalf("expected agy_signed_out unhealthy probe, got %+v", probe)
	}

	req := httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil)
	ch := router.agyChannelConfig(req)
	if ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Healthy || ch.Bridge.Status != "agy_signed_out" {
		t.Fatalf("expected channel gateway_available=false and agy_signed_out, got %+v", ch)
	}

	rt := router.probeAgyRuntime(context.Background())
	if rt.State != runtimeStateSignedOut || rt.Reason != "agy_signed_out" {
		t.Fatalf("expected runtime status signed_out/agy_signed_out, got %+v", rt)
	}

	// Simulate user signing in and cache expiring.
	signedInScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.13"; exit 0; fi
if [ "$1" = "models" ]; then echo "gemini-4-carbon"; exit 0; fi
exit 0
`
	if err := os.WriteFile(agyPath, []byte(signedInScript), 0o755); err != nil {
		t.Fatalf("write signed-in agy: %v", err)
	}
	router.agyMu.Lock()
	router.agyAuth.checkedAt = time.Time{}
	router.agyMu.Unlock()

	recovered := router.refreshAgyAdapterProbe()
	if !recovered.Healthy || recovered.Status != "ready" {
		t.Fatalf("expected ready probe after signing in, got %+v", recovered)
	}
}

func TestB14AgyProbeExposesCLIVersionAndMinimumVersionWhenOutdated(t *testing.T) {
	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	outdatedScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.4.99"; exit 0; fi
exit 0
`
	if err := os.WriteFile(agyPath, []byte(outdatedScript), 0o755); err != nil {
		t.Fatalf("write outdated agy: %v", err)
	}

	router := &Router{
		cfg: config.Config{
			Listen: "127.0.0.1:8787",
			Agy: config.AgyConfig{
				Enabled:    true,
				AdapterBin: adapterPath,
				Env: map[string]string{
					"PATH":                    dir,
					agybridge.AgyBinaryEnvKey: agyPath,
				},
			},
		},
		agyAdapter: newAgyAdapterSupervisor(),
	}

	probe := router.refreshAgyAdapterProbe()
	if probe.Healthy || probe.Status != "agy_unsupported" || probe.CLIVersion != "1.4.99" || probe.MinimumCLIVersion != "1.5.0" {
		t.Fatalf("expected agy_unsupported with versions 1.4.99/1.5.0, got %+v", probe)
	}

	req := httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil)
	ch := router.agyChannelConfig(req)
	if ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.CLIVersion != "1.4.99" || ch.Bridge.MinimumCLIVersion != "1.5.0" {
		t.Fatalf("expected channel bridge to include cli_version=1.4.99 and minimum_cli_version=1.5.0, got %+v", ch.Bridge)
	}
}

func TestC14C15GlobalListAndReadPreserveMissingDirectorySessionsAsReadOnly(t *testing.T) {
	parentDir := t.TempDir()
	projectDir := filepath.Join(parentDir, "remove-fixture")
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatalf("mkdir projectDir: %v", err)
	}
	registry, err := projects.NewRegistry([]config.ProjectConfig{
		{ID: "remove-fixture", Name: "Remove Fixture", Path: projectDir},
	})
	if err != nil {
		t.Fatalf("new project registry: %v", err)
	}
	// Remove the registered workspace directory after registration (C14/C15).
	if err := os.Remove(projectDir); err != nil {
		t.Fatalf("remove projectDir: %v", err)
	}

	router := &Router{
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
		cfg: config.Config{
			BrowseRoots: []string{parentDir},
		},
	}

	// Strict write-path scope check must still reject missing directory.
	if _, ok := router.gatewayScopeForPath(projectDir); ok {
		t.Fatalf("expected strict gatewayScopeForPath to reject missing directory")
	}
	// Read-only history scope helper must resolve it as missing=true.
	histScope, ok := router.gatewayReadOnlyScopeForHistoryPath(projectDir)
	if !ok || !histScope.missing || histScope.project.ID != "remove-fixture" {
		t.Fatalf("expected missing read-only history scope for remove-fixture, got ok=%v scope=%+v", ok, histScope)
	}

	policy := &appServerGatewayPolicy{
		router:         router,
		runtimeID:      appServerRuntimeAgyID,
		allowedThreads: map[string]appServerGatewayAllowedThread{},
	}
	upstreamPayload, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"result": map[string]any{
			"data": []map[string]any{
				{
					"id":                   "sess-removed",
					"cwd":                  projectDir,
					"name":                 "Removed Fixture Session",
					"canAcceptDirectInput": true,
				},
			},
			"nextCursor": nil,
		},
	})
	if err != nil {
		t.Fatalf("marshal upstream payload: %v", err)
	}
	if policy.pendingThreads == nil {
		policy.pendingThreads = map[string]appServerGatewayPendingThreadRequest{}
	}
	if policy.allowedThreads == nil {
		policy.allowedThreads = map[string]appServerGatewayAllowedThread{}
	}
	var reqFrame struct {
		ID json.RawMessage `json:"id"`
	}
	_ = json.Unmarshal(upstreamPayload, &reqFrame)
	if err := policy.rememberPendingThreadRequest(&reqFrame.ID, appServerGatewayPendingThreadRequest{
		method:          "thread/list",
		globalDiscovery: true,
	}); err != nil {
		t.Fatalf("rememberPendingThreadRequest failed: %v", err)
	}
	rewritten, forward, policyErr := policy.observeUpstreamFrame(websocket.TextMessage, upstreamPayload)
	if !forward || policyErr != nil {
		t.Fatalf("observeUpstreamFrame global list failed: forward=%v err=%+v", forward, policyErr)
	}
	allowedEntry, ok := policy.allowedThread("sess-removed")
	if !ok || !allowedEntry.readOnly || !allowedEntry.cwdMissing || allowedEntry.canAcceptDirectInput {
		t.Fatalf("expected read-only cwdMissing allowed thread, got ok=%v %+v", ok, allowedEntry)
	}

	var decoded struct {
		Result struct {
			Data []struct {
				ID                   string         `json:"id"`
				CanAcceptDirectInput bool           `json:"canAcceptDirectInput"`
				CwdMissing           bool           `json:"cwdMissing"`
				MimiRemote           map[string]any `json:"mimiRemote"`
			} `json:"data"`
		} `json:"result"`
	}
	if err := json.Unmarshal(rewritten, &decoded); err != nil {
		t.Fatalf("unmarshal rewritten global list: %v", err)
	}
	if len(decoded.Result.Data) != 1 || decoded.Result.Data[0].ID != "sess-removed" ||
		decoded.Result.Data[0].CanAcceptDirectInput || !decoded.Result.Data[0].CwdMissing ||
		decoded.Result.Data[0].MimiRemote["cwdMissing"] != true {
		t.Fatalf("unexpected rewritten missing-dir item: %s", string(rewritten))
	}

	// Verify thread/read validation succeeds for the missing-dir history.
	readRaw, _ := json.Marshal(map[string]any{
		"thread": map[string]any{
			"id":  "sess-removed",
			"cwd": projectDir,
		},
	})
	if err := policy.validateReadOnlyThreadResponse(readRaw, appServerGatewayPendingThreadRequest{
		method:   "thread/read",
		threadID: "sess-removed",
	}); err != nil {
		t.Fatalf("expected validateReadOnlyThreadResponse to allow missing-dir history read, got %v", err)
	}
}

func TestC14C15Round2RejectsOutOfScopeSymlinkEscapeInMissingPathFallback(t *testing.T) {
	allowedRoot := t.TempDir()
	outsideRoot := t.TempDir()
	projectDir := filepath.Join(allowedRoot, "project")
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatal(err)
	}
	registry, err := projects.NewRegistry([]config.ProjectConfig{
		{ID: "proj", Name: "Proj", Path: projectDir},
	})
	if err != nil {
		t.Fatal(err)
	}
	router := &Router{
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
		cfg: config.Config{
			BrowseRoots: []string{allowedRoot},
		},
	}

	// 1) Leaf symlink inside project pointing to an existing directory outside allowed scope.
	escapeLink := filepath.Join(projectDir, "escape-link")
	if err := os.Symlink(outsideRoot, escapeLink); err != nil {
		t.Fatal(err)
	}
	if scope, ok := router.gatewayReadOnlyScopeForHistoryPath(escapeLink); ok {
		t.Fatalf("out-of-scope leaf symlink MUST NOT be accepted via missing-path fallback: scope=%+v", scope)
	}

	// 2) Non-existent child underneath an out-of-scope symlink.
	escapeChild := filepath.Join(escapeLink, "missing-child")
	if scope, ok := router.gatewayReadOnlyScopeForHistoryPath(escapeChild); ok {
		t.Fatalf("missing child under out-of-scope symlink MUST NOT be accepted: scope=%+v", scope)
	}

	// 3) Dangling symlink inside project pointing outside scope.
	danglingLink := filepath.Join(projectDir, "dangling-link")
	if err := os.Symlink(filepath.Join(outsideRoot, "nonexistent"), danglingLink); err != nil {
		t.Fatal(err)
	}
	if scope, ok := router.gatewayReadOnlyScopeForHistoryPath(danglingLink); ok {
		t.Fatalf("dangling symlink MUST NOT be accepted as missing dir: scope=%+v", scope)
	}
	if scope, ok := router.gatewayReadOnlyScopeForHistoryPath(filepath.Join(danglingLink, "sub")); ok {
		t.Fatalf("child under dangling symlink MUST NOT be accepted: scope=%+v", scope)
	}
}

func TestC15Round2GlobalListDiscoversDeletedBrowseOnlyDirectoryAsReadOnly(t *testing.T) {
	browseRoot := t.TempDir()
	otherProject := filepath.Join(t.TempDir(), "other-proj")
	if err := os.MkdirAll(otherProject, 0o755); err != nil {
		t.Fatal(err)
	}
	browseOnlyDir := filepath.Join(browseRoot, "ephemeral-browse-dir")
	if err := os.MkdirAll(browseOnlyDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(browseOnlyDir); err != nil {
		t.Fatal(err)
	}

	registry, err := projects.NewRegistry([]config.ProjectConfig{
		{ID: "other", Name: "Other", Path: otherProject},
	})
	if err != nil {
		t.Fatal(err)
	}
	router := &Router{
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
		cfg: config.Config{
			BrowseRoots: []string{browseRoot},
		},
	}
	policy := &appServerGatewayPolicy{
		router:         router,
		runtimeID:      appServerRuntimeAgyID,
		allowedThreads: map[string]appServerGatewayAllowedThread{},
	}

	upstreamPayload, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"result": map[string]any{
			"data": []map[string]any{
				{
					"id":                   "sess-browse-deleted",
					"cwd":                  browseOnlyDir,
					"name":                 "Browse Only Deleted Session",
					"canAcceptDirectInput": true,
				},
			},
			"nextCursor": nil,
		},
	})
	if policy.pendingThreads == nil {
		policy.pendingThreads = map[string]appServerGatewayPendingThreadRequest{}
	}
	if policy.allowedThreads == nil {
		policy.allowedThreads = map[string]appServerGatewayAllowedThread{}
	}
	var reqFrame struct {
		ID json.RawMessage `json:"id"`
	}
	_ = json.Unmarshal(upstreamPayload, &reqFrame)
	if err := policy.rememberPendingThreadRequest(&reqFrame.ID, appServerGatewayPendingThreadRequest{
		method:          "thread/list",
		globalDiscovery: true,
	}); err != nil {
		t.Fatalf("rememberPendingThreadRequest failed: %v", err)
	}
	rewritten, forward, policyErr := policy.observeUpstreamFrame(websocket.TextMessage, upstreamPayload)
	if !forward || policyErr != nil {
		t.Fatalf("observeUpstreamFrame global list failed: forward=%v err=%+v", forward, policyErr)
	}
	allowedEntry, ok := policy.allowedThread("sess-browse-deleted")
	if !ok || !allowedEntry.readOnly || !allowedEntry.cwdMissing || allowedEntry.canAcceptDirectInput {
		t.Fatalf("deleted browse-only dir must be preserved in global list as readOnly+cwdMissing, got ok=%v %+v", ok, allowedEntry)
	}
	if !strings.Contains(string(rewritten), `"cwdMissing":true`) {
		t.Fatalf("expected cwdMissing=true in rewritten global list: %s", string(rewritten))
	}

	readRaw, _ := json.Marshal(map[string]any{
		"thread": map[string]any{
			"id":  "sess-browse-deleted",
			"cwd": browseOnlyDir,
		},
	})
	if err := policy.validateReadOnlyThreadResponse(readRaw, appServerGatewayPendingThreadRequest{
		method:   "thread/read",
		threadID: "sess-browse-deleted",
	}); err != nil {
		t.Fatalf("expected cold thread/read to succeed for deleted browse-only dir, got %v", err)
	}
}

func TestC14Round2RestoredDirectoryRefreshesListAndDetailPermissionsOnSameConnection(t *testing.T) {
	parentDir := t.TempDir()
	projectDir := filepath.Join(parentDir, "move-fixture")
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatal(err)
	}
	registry, err := projects.NewRegistry([]config.ProjectConfig{
		{ID: "move-fixture", Name: "Move Fixture", Path: projectDir},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(projectDir); err != nil {
		t.Fatal(err)
	}

	router := &Router{
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
	}
	policy := &appServerGatewayPolicy{
		router:         router,
		runtimeID:      appServerRuntimeAgyID,
		pendingThreads: map[string]appServerGatewayPendingThreadRequest{},
		allowedThreads: map[string]appServerGatewayAllowedThread{},
	}

	// Step 1: While directory is missing, global list caches the thread as readOnly + cwdMissing.
	listPayload, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"result": map[string]any{
			"data": []map[string]any{
				{"id": "sess-move", "cwd": projectDir, "canAcceptDirectInput": true},
			},
			"nextCursor": nil,
		},
	})
	listID := json.RawMessage(`1`)
	if err := policy.rememberPendingThreadRequest(&listID, appServerGatewayPendingThreadRequest{
		method:          "thread/list",
		globalDiscovery: true,
	}); err != nil {
		t.Fatal(err)
	}
	if _, forward, policyErr := policy.observeUpstreamFrame(websocket.TextMessage, listPayload); !forward || policyErr != nil {
		t.Fatalf("global list failed: forward=%v err=%+v", forward, policyErr)
	}
	missingAllowed, ok := policy.allowedThread("sess-move")
	if !ok || !missingAllowed.cwdMissing || !missingAllowed.readOnly {
		t.Fatalf("expected missing-dir thread cached as readOnly+cwdMissing, got ok=%v %+v", ok, missingAllowed)
	}

	// Step 2: Restore directory on disk!
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatal(err)
	}

	// Step 3: On the SAME connection, thread/read must clear stale cwdMissing/readOnly cache and return writable!
	reqID := json.RawMessage(`2`)
	if err := policy.rememberPendingThreadRequest(&reqID, appServerGatewayPendingThreadRequest{
		method:   "thread/read",
		threadID: "sess-move",
	}); err != nil {
		t.Fatal(err)
	}
	readPayload, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"result": map[string]any{
			"thread": map[string]any{
				"id":                   "sess-move",
				"cwd":                  projectDir,
				"canAcceptDirectInput": true,
				"cwdMissing":           false,
			},
		},
	})
	var readFrame appServerGatewayFrame
	if err := json.Unmarshal(readPayload, &readFrame); err != nil {
		t.Fatal(err)
	}
	outPayload, forward, policyErr := policy.finishUpstreamThreadResponse(readPayload, readFrame)
	if policyErr != nil || !forward {
		t.Fatalf("expected restored thread/read to succeed, forward=%v err=%+v", forward, policyErr)
	}
	var readDecoded struct {
		Result struct {
			Thread struct {
				CanAcceptDirectInput bool `json:"canAcceptDirectInput"`
				CwdMissing           bool `json:"cwdMissing"`
			} `json:"thread"`
		} `json:"result"`
	}
	if err := json.Unmarshal(outPayload, &readDecoded); err != nil {
		t.Fatal(err)
	}
	if !readDecoded.Result.Thread.CanAcceptDirectInput || readDecoded.Result.Thread.CwdMissing {
		t.Fatalf("restored directory detail MUST be writable (not stuck read-only): %s", string(outPayload))
	}
	refreshed, ok := policy.allowedThread("sess-move")
	if !ok || refreshed.readOnly || refreshed.cwdMissing || !refreshed.canAcceptDirectInput {
		t.Fatalf("expected allowedThread cache to refresh after path restore, got %+v", refreshed)
	}
}

func TestB13Round2ImmediateConsistencyAcrossConfigStatusAndWSHandshakeAfterBinaryRemoval(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapterPath := filepath.Join(dir, "fake-agy-adapter")
	agyBin := filepath.Join(dir, "agy")
	adapterScript := `#!/bin/sh
if [ "$1" = "--version" ]; then
  echo "mimi-agy-adapter 0.1.0"
  exit 0
fi
if [ "$1" = "--capabilities" ]; then
  echo '{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize","thread/list","thread/read","thread/start","turn/start"],"fullAccess":true,"agy":{"minimumVersion":"1.5.0"}}'
  exit 0
fi
exit 0
`
	agyScript := `#!/bin/sh
if [ "$1" = "--version" ]; then
  echo "1.5.14"
  exit 0
fi
if [ "$1" = "models" ]; then
  echo "gemini-4-carbon"
  exit 0
fi
exit 0
`
	if err := os.WriteFile(adapterPath, []byte(adapterScript), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(agyBin, []byte(agyScript), 0o755); err != nil {
		t.Fatal(err)
	}
	projectDir := filepath.Join(dir, "proj")
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatal(err)
	}
	registry, err := projects.NewRegistry([]config.ProjectConfig{{ID: "proj", Name: "Proj", Path: projectDir}})
	if err != nil {
		t.Fatal(err)
	}
	cfg := config.Config{
		Auth: config.AuthConfig{Token: "0123456789abcdef0123456789abcdef"},
		Agy: config.AgyConfig{
			Enabled:    true,
			AdapterBin: adapterPath,
			Env: map[string]string{
				"PATH":                    dir,
				agybridge.AgyBinaryEnvKey: agyBin,
			},
		},
	}
	router := &Router{
		cfg:        cfg,
		projects:   registry,
		agyAdapter: newAgyAdapterSupervisor(),
		upgrader:   websocket.Upgrader{},
	}

	// Warm probe cache: agy is healthy and fresh (well inside 5s cache TTL).
	if p := router.refreshAgyAdapterProbe(); !p.Healthy || p.Status != "ready" {
		t.Fatalf("expected initial probe ready, got %+v", p)
	}

	srv := httptest.NewServer(http.HandlerFunc(router.appServerAgyGatewayWS))
	defer srv.Close()

	// Remove the agy binary and IMMEDIATELY (0ms wait!) check config, runtime status, and WS handshake.
	if err := os.Remove(agyBin); err != nil {
		t.Fatal(err)
	}

	// 1) /api/app-server/config must IMMEDIATELY report gateway_available=false and agy_missing.
	cfgReq := httptest.NewRequest("GET", srv.URL+"/api/app-server/config", nil)
	ch := router.agyChannelConfig(cfgReq)
	if ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Status != "agy_missing" {
		t.Fatalf("config MUST immediately reflect agy_missing with 0ms wait, got %+v", ch)
	}

	// 2) runtime/status probe must IMMEDIATELY report agy_missing.
	rt := router.probeAgyRuntime(context.Background())
	if rt.State != runtimeStateUnavailable || rt.Reason != "agy_missing" {
		t.Fatalf("runtime/status MUST immediately report agy_missing, got %+v", rt)
	}

	// 3) New WS handshake must IMMEDIATELY reject with -32081 / AGY_ADAPTER_UNAVAILABLE / agy_missing.
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/api/app-server/ws?runtime=agy"
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, map[string][]string{
		"Authorization": {"Bearer " + cfg.Auth.Token},
	})
	if err != nil {
		t.Fatalf("dial ws failed: %v", err)
	}
	defer conn.Close()
	_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, msg, err := conn.ReadMessage()
	if err != nil {
		t.Fatalf("expected immediate gateway error frame on WS, got err=%v", err)
	}
	var errFrame struct {
		Error struct {
			Code    int            `json:"code"`
			Message string         `json:"message"`
			Data    map[string]any `json:"data"`
		} `json:"error"`
	}
	if err := json.Unmarshal(msg, &errFrame); err != nil {
		t.Fatalf("unmarshal ws error frame: %v raw=%s", err, string(msg))
	}
	if errFrame.Error.Code != -32081 || errFrame.Error.Data["bridgeStatus"] != "agy_missing" {
		t.Fatalf("expected -32081 with bridgeStatus=agy_missing immediately on WS, got %s", string(msg))
	}
}

func TestC11Round2ExternalHolderRejectionDistinguishedFromReadOnlySubsession(t *testing.T) {
	projectDir := t.TempDir()
	registry, err := projects.NewRegistry([]config.ProjectConfig{
		{ID: "proj", Name: "Proj", Path: projectDir},
	})
	if err != nil {
		t.Fatal(err)
	}
	router := &Router{
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
	}
	policy := &appServerGatewayPolicy{
		router:         router,
		runtimeID:      appServerRuntimeAgyID,
		pendingThreads: map[string]appServerGatewayPendingThreadRequest{},
		allowedThreads: map[string]appServerGatewayAllowedThread{},
	}

	// 1) Initial idle list loads session as writable.
	policy.allowThread(appServerGatewayAllowedThread{
		id:                   "sess-c11",
		runtimeID:            appServerRuntimeAgyID,
		cwd:                  projectDir,
		scopeID:              "proj",
		canAcceptDirectInput: true,
		directInputKnown:     true,
		readOnly:             false,
	})

	// 2) Mac CLI enters busy -> thread/read returns canAcceptDirectInput=false (external holder, NOT readOnly subsession).
	reqID := json.RawMessage(`10`)
	if err := policy.rememberPendingThreadRequest(&reqID, appServerGatewayPendingThreadRequest{
		method:   "thread/read",
		threadID: "sess-c11",
	}); err != nil {
		t.Fatal(err)
	}
	busyRead, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      10,
		"result": map[string]any{
			"thread": map[string]any{
				"id":                   "sess-c11",
				"cwd":                  projectDir,
				"canAcceptDirectInput": false,
				"claudeOwner": map[string]any{
					"entrypoint": "desktop",
					"kind":       "desktop",
					"status":     "busy",
				},
			},
		},
	})
	var busyFrame appServerGatewayFrame
	_ = json.Unmarshal(busyRead, &busyFrame)
	if _, forward, policyErr := policy.finishUpstreamThreadResponse(busyRead, busyFrame); !forward || policyErr != nil {
		t.Fatalf("expected busy thread/read to succeed: forward=%v err=%+v", forward, policyErr)
	}

	// 3) turn/start & turn/interrupt must be rejected with external-holder message (NOT "只读子会话").
	startReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      11,
		"method":  "turn/start",
		"params": map[string]any{
			"threadId": "sess-c11",
			"cwd":      projectDir,
			"input":    []map[string]any{{"type": "text", "text": "hello"}},
		},
	})
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, startReq); policyErr == nil {
		t.Fatal("expected turn/start to be rejected while Mac holds session")
	} else {
		if strings.Contains(policyErr.message, "只读子会话") {
			t.Fatalf("external-holder rejection MUST NOT claim 只读子会话: %q", policyErr.message)
		}
		if !strings.Contains(policyErr.message, "电脑端其他进程") {
			t.Fatalf("expected external-holder guidance in error, got %q", policyErr.message)
		}
	}

	interruptReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      12,
		"method":  "turn/interrupt",
		"params": map[string]any{
			"threadId": "sess-c11",
		},
	})
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, interruptReq); policyErr == nil {
		t.Fatal("expected turn/interrupt to be rejected while Mac holds session")
	} else {
		if strings.Contains(policyErr.message, "只读子会话") {
			t.Fatalf("external-holder interrupt rejection MUST NOT claim 只读子会话: %q", policyErr.message)
		}
		if !strings.Contains(policyErr.message, "电脑端其他进程") {
			t.Fatalf("expected external-holder guidance in interrupt error, got %q", policyErr.message)
		}
	}

	// 4) Structural read-only subsession STILL reports "只读子会话".
	policy.allowThread(appServerGatewayAllowedThread{
		id:                   "subagent-c11",
		runtimeID:            appServerRuntimeAgyID,
		cwd:                  projectDir,
		scopeID:              "proj",
		canAcceptDirectInput: false,
		directInputKnown:     true,
		readOnly:             true,
	})
	subStart, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      13,
		"method":  "turn/start",
		"params": map[string]any{
			"threadId": "subagent-c11",
			"cwd":      projectDir,
			"input":    []map[string]any{{"type": "text", "text": "hello"}},
		},
	})
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, subStart); policyErr == nil || !strings.Contains(policyErr.message, "只读子会话") {
		t.Fatalf("structural read-only subsession should keep 只读子会话 wording, got %+v", policyErr)
	}

	// 5) Mac returns idle -> thread/read returns canAcceptDirectInput=true -> turn/start succeeds again!
	reqIDIdle := json.RawMessage(`14`)
	if err := policy.rememberPendingThreadRequest(&reqIDIdle, appServerGatewayPendingThreadRequest{
		method:   "thread/read",
		threadID: "sess-c11",
	}); err != nil {
		t.Fatal(err)
	}
	idleRead, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      14,
		"result": map[string]any{
			"thread": map[string]any{
				"id":                   "sess-c11",
				"cwd":                  projectDir,
				"canAcceptDirectInput": true,
			},
		},
	})
	var idleFrame appServerGatewayFrame
	_ = json.Unmarshal(idleRead, &idleFrame)
	if _, forward, policyErr := policy.finishUpstreamThreadResponse(idleRead, idleFrame); !forward || policyErr != nil {
		t.Fatalf("expected idle thread/read to succeed: forward=%v err=%+v", forward, policyErr)
	}
	startAfterIdle, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      15,
		"method":  "turn/start",
		"params": map[string]any{
			"threadId": "sess-c11",
			"cwd":      projectDir,
			"input":    []map[string]any{{"type": "text", "text": "after idle"}},
		},
	})
	if _, policyErr := policy.validateClientFrame(websocket.TextMessage, startAfterIdle); policyErr != nil {
		t.Fatalf("expected turn/start to succeed after Mac becomes idle, got %+v", policyErr)
	}
}

func TestB11Round2SlowOrUnknownAuthProbeDoesNotReportReadyAndPassesIsolatedAccountFlags(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	oldTimeout := agyAuthProbeTimeout
	agyAuthProbeTimeout = 150 * time.Millisecond
	t.Cleanup(func() { agyAuthProbeTimeout = oldTimeout })

	dir := t.TempDir()
	adapterPath := writeFakeAgyAdapterScript(t, dir)
	agyPath := filepath.Join(dir, "agy")
	argsLog := filepath.Join(dir, "models-args.txt")

	// 1) Slow/hanging probe must yield agy_auth_unknown (Healthy=false), NEVER ready!
	// Strict script mirrors real `agy 1.5.14`: only accepts global --gemini_dir / --app_data_dir BEFORE `models`.
	slowScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
echo "$@" > "` + argsLog + `"
while [ $# -gt 0 ]; do
  case "$1" in
    --gemini_dir|--app_data_dir) shift 2 ;;
    models)
      shift
      if [ $# -gt 0 ]; then echo "Usage: agy models [flags]" >&2; exit 2; fi
      /bin/sleep 2
      exit 0
      ;;
    *) echo "flags provided but not defined: $1" >&2; exit 2 ;;
  esac
done
exit 2
`
	if err := os.WriteFile(agyPath, []byte(slowScript), 0o755); err != nil {
		t.Fatal(err)
	}
	router := &Router{
		cfg: config.Config{
			Listen: "127.0.0.1:8787",
			Agy: config.AgyConfig{
				Enabled:    true,
				AdapterBin: adapterPath,
				Env: map[string]string{
					"PATH":                        dir,
					agybridge.AgyBinaryEnvKey:     agyPath,
					agybridge.AgyGeminiDirEnvKey:  ".gemini-isolated",
					agybridge.AgyAppDataDirEnvKey: "antigravity-custom",
				},
			},
		},
		agyAdapter: newAgyAdapterSupervisor(),
	}

	probe := router.refreshAgyAdapterProbe()
	if probe.Healthy || probe.Status != "agy_auth_unknown" {
		t.Fatalf("slow/unknown auth probe MUST NOT report ready; got %+v", probe)
	}
	ch := router.agyChannelConfig(httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil))
	if ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Status != "agy_auth_unknown" {
		t.Fatalf("config MUST NOT report gateway_available=true when auth probe is unknown; got %+v", ch)
	}
	rt := router.probeAgyRuntime(context.Background())
	if rt.State != runtimeStateUnavailable || rt.Reason != "agy_auth_unknown" {
		t.Fatalf("runtime status should report unavailable/agy_auth_unknown, got %+v", rt)
	}

	// Verify isolated ACP account flags were forwarded in global underscore form BEFORE `models`.
	recordedArgsBytes, err := os.ReadFile(argsLog)
	if err != nil {
		t.Fatalf("expected agy models to record args: %v", err)
	}
	recordedArgs := strings.TrimSpace(string(recordedArgsBytes))
	wantArgs := "--gemini_dir .gemini-isolated --app_data_dir antigravity-custom models"
	if recordedArgs != wantArgs {
		t.Fatalf("expected %q, got %q", wantArgs, recordedArgs)
	}

	// 2) Once probe becomes fast & signed-in (still validating strict real-CLI flag order), short unknown cache TTL expires and probe recovers cleanly.
	fastSignedIn := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --gemini_dir|--app_data_dir) shift 2 ;;
    models)
      shift
      if [ $# -gt 0 ]; then echo "Usage: agy models [flags]" >&2; exit 2; fi
      echo "gemini-4-carbon"
      exit 0
      ;;
    *) echo "flags provided but not defined: $1" >&2; exit 2 ;;
  esac
done
exit 2
`
	if err := os.WriteFile(agyPath, []byte(fastSignedIn), 0o755); err != nil {
		t.Fatal(err)
	}
	router.agyMu.Lock()
	router.agyAuth.checkedAt = time.Now().UTC().Add(-agyAuthUnknownCacheTTL - time.Second)
	router.agyProbe.CheckedAt = time.Now().UTC().Add(-agyAuthUnknownCacheTTL - time.Second)
	router.agyMu.Unlock()

	recovered := router.currentAgyAdapterProbe()
	if !recovered.Healthy || recovered.Status != "ready" {
		t.Fatalf("expected recovery to ready after short unknown retry TTL, got %+v", recovered)
	}
}

func TestC14C15Round3PathRestorePreservesPermanentReadOnlyProvenanceAndRefreshesProjectAPI(t *testing.T) {
	parentDir := t.TempDir()
	projectDir := filepath.Join(parentDir, "registered-proj")
	browseRoot := filepath.Join(parentDir, "browse-root")
	browseSub := filepath.Join(browseRoot, "browse-missing")
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(browseSub, 0o755); err != nil {
		t.Fatal(err)
	}
	registry, err := projects.NewRegistry([]config.ProjectConfig{
		{ID: "reg-1", Name: "Registered", Path: projectDir},
	})
	if err != nil {
		t.Fatal(err)
	}
	router := &Router{
		cfg: config.Config{
			BrowseRoots: []string{browseRoot},
		},
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
	}
	policy := &appServerGatewayPolicy{
		router:         router,
		runtimeID:      appServerRuntimeAgyID,
		pendingThreads: map[string]appServerGatewayPendingThreadRequest{},
		allowedThreads: map[string]appServerGatewayAllowedThread{},
	}

	// Remove both directories while gateway is running.
	if err := os.RemoveAll(projectDir); err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(browseSub); err != nil {
		t.Fatal(err)
	}

	// 1) /api/projects dynamically reports missing=true before restart.
	rec1 := httptest.NewRecorder()
	router.projectsHandler(rec1, httptest.NewRequest("GET", "http://127.0.0.1:8787/api/projects", nil))
	var projectsBefore struct {
		Projects []projects.Project `json:"projects"`
	}
	if err := json.Unmarshal(rec1.Body.Bytes(), &projectsBefore); err != nil {
		t.Fatal(err)
	}
	if len(projectsBefore.Projects) != 1 || !projectsBefore.Projects[0].Missing {
		t.Fatalf("expected /api/projects to report missing=true when dir removed, got %+v", projectsBefore.Projects)
	}

	// 2) Global thread/list discovers:
	//    - subagent-missing (registered project + parentThreadId != "" + cwdMissing)
	//    - browse-missing (browse_roots + cwdMissing)
	//    - normal-missing (registered project + cwdMissing ONLY)
	listID := json.RawMessage(`100`)
	if err := policy.rememberPendingThreadRequest(&listID, appServerGatewayPendingThreadRequest{
		method:           "thread/list",
		globalDiscovery:  true,
		responseLimit:    25,
		responseLimitSet: true,
	}); err != nil {
		t.Fatal(err)
	}
	globalPayload, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      100,
		"result": map[string]any{
			"data": []map[string]any{
				{
					"id":                   "subagent-missing",
					"parentThreadId":       "parent-1",
					"cwd":                  projectDir,
					"canAcceptDirectInput": true,
				},
				{
					"id":                   "browse-missing",
					"cwd":                  browseSub,
					"canAcceptDirectInput": true,
				},
				{
					"id":                   "normal-missing",
					"cwd":                  projectDir,
					"canAcceptDirectInput": true,
				},
			},
			"nextCursor": nil,
		},
	})
	var listFrame appServerGatewayFrame
	_ = json.Unmarshal(globalPayload, &listFrame)
	if _, forward, policyErr := policy.finishUpstreamThreadResponse(globalPayload, listFrame); !forward || policyErr != nil {
		t.Fatalf("global list failed: forward=%v err=%+v", forward, policyErr)
	}

	// 3) Restore BOTH directories on disk without restarting gateway!
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(browseSub, 0o755); err != nil {
		t.Fatal(err)
	}

	// /api/projects MUST immediately clear missing=true without restart!
	rec2 := httptest.NewRecorder()
	router.projectsHandler(rec2, httptest.NewRequest("GET", "http://127.0.0.1:8787/api/projects", nil))
	var projectsAfter struct {
		Projects []projects.Project `json:"projects"`
	}
	if err := json.Unmarshal(rec2.Body.Bytes(), &projectsAfter); err != nil {
		t.Fatal(err)
	}
	if len(projectsAfter.Projects) != 1 || projectsAfter.Projects[0].Missing {
		t.Fatalf("expected /api/projects to clear missing after dir restore, got %+v", projectsAfter.Projects)
	}

	// 4) Run thread/read on all 3 threads after restore:
	//    - normal-missing: clears cwdMissing AND becomes writable!
	//    - subagent-missing: clears cwdMissing, MUST STAY readOnly (readOnlySubagent preserved)!
	//    - browse-missing: clears cwdMissing, MUST STAY readOnly (readOnlyBrowseScope preserved)!
	readThread := func(reqID int, threadID, cwd, parentID string) {
		rawID := json.RawMessage(fmt.Sprintf("%d", reqID))
		if err := policy.rememberPendingThreadRequest(&rawID, appServerGatewayPendingThreadRequest{
			method:   "thread/read",
			threadID: threadID,
		}); err != nil {
			t.Fatal(err)
		}
		threadObj := map[string]any{
			"id":                   threadID,
			"cwd":                  cwd,
			"canAcceptDirectInput": true,
		}
		if parentID != "" {
			threadObj["parentThreadId"] = parentID
		}
		payload, _ := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      reqID,
			"result":  map[string]any{"thread": threadObj},
		})
		var frame appServerGatewayFrame
		_ = json.Unmarshal(payload, &frame)
		if _, forward, policyErr := policy.finishUpstreamThreadResponse(payload, frame); !forward || policyErr != nil {
			t.Fatalf("thread/read %s failed: forward=%v err=%+v", threadID, forward, policyErr)
		}
	}

	readThread(101, "normal-missing", projectDir, "")
	readThread(102, "subagent-missing", projectDir, "") // Note: detail omits parentThreadId, provenance from global list must STILL hold!
	readThread(103, "browse-missing", browseSub, "")

	normalAllowed, _ := policy.allowedThread("normal-missing")
	if normalAllowed.cwdMissing || normalAllowed.readOnly || !normalAllowed.canAcceptDirectInput {
		t.Fatalf("normal-missing should recover writable after restore, got %+v", normalAllowed)
	}
	subAllowed, _ := policy.allowedThread("subagent-missing")
	if subAllowed.cwdMissing || !subAllowed.readOnly || !subAllowed.readOnlySubagent || subAllowed.canAcceptDirectInput {
		t.Fatalf("subagent-missing MUST preserve readOnlySubagent after path restore, got %+v", subAllowed)
	}
	browseAllowed, _ := policy.allowedThread("browse-missing")
	if browseAllowed.cwdMissing || !browseAllowed.readOnly || !browseAllowed.readOnlyBrowseScope || browseAllowed.canAcceptDirectInput {
		t.Fatalf("browse-missing MUST preserve readOnlyBrowseScope after path restore, got %+v", browseAllowed)
	}

	// 5) Also verify threadsFromResult checks ParentThreadID even when discovered directly via detail response!
	directSub := policy.threadsFromResult(
		json.RawMessage(`{"thread":{"id":"direct-sub","parentThreadId":"parent-2","cwd":`+strconv.Quote(projectDir)+`,"canAcceptDirectInput":true}}`),
		appServerGatewayPendingThreadRequest{method: "thread/read", threadID: "direct-sub"},
	)
	if len(directSub) != 1 || !directSub[0].readOnly || !directSub[0].readOnlySubagent || directSub[0].canAcceptDirectInput {
		t.Fatalf("threadsFromResult MUST mark parentThreadId thread as readOnlySubagent, got %+v", directSub)
	}
}

func TestB11Round4SlowColdAgyProbeStaysConsistentAcrossConfigAndRuntimeStatus(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	if agyRuntimeProbeTimeout < agyAuthProbeTimeout || runtimebudget.ProbeGenerationTimeout < agyAuthProbeTimeout {
		t.Fatalf(
			"agy runtime status budget (%s / %s) MUST cover cold auth probe timeout (%s)",
			agyRuntimeProbeTimeout,
			runtimebudget.ProbeGenerationTimeout,
			agyAuthProbeTimeout,
		)
	}

	dir := t.TempDir()
	residentBridge := writeTestBridge(t, `#!/bin/sh
IFS= read -r initialize
printf '{"id":1,"result":{"userAgent":"mimi-agy-adapter/0.1.0"}}\n'
IFS= read -r initialized
while IFS= read -r line; do :; done
`)
	adapterWrapper := filepath.Join(dir, "mimi-agy-adapter")
	wrapperScript := `#!/bin/sh
case "$1" in
  --version)
    echo "mimi-agy-adapter 0.1.0"
    exit 0
    ;;
  --capabilities)
    echo '{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize","thread/list","thread/start","turn/start","model/list"],"fullAccess":true,"agy":{"minimumVersion":"1.5.0"}}'
    exit 0
    ;;
  *)
    exec "` + residentBridge + `" "$@"
    ;;
esac
`
	if err := os.WriteFile(adapterWrapper, []byte(wrapperScript), 0o755); err != nil {
		t.Fatal(err)
	}

	// Simulate real slow-but-healthy agy cold auth probe taking > 4s (past old claudeRuntimeProbeTimeout).
	agyPath := filepath.Join(dir, "agy")
	slowReadyAgy := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
/bin/sleep 4.2
echo "gemini-4-carbon"
exit 0
`
	if err := os.WriteFile(agyPath, []byte(slowReadyAgy), 0o755); err != nil {
		t.Fatal(err)
	}

	upstreamURL, _, _ := fakeAppServerUpstream(t, runtimeStatusCodexResponder(t))
	handler, _ := appServerGatewayRouterFixtureWithConfig(t, upstreamURL, func(cfg *config.Config) {
		cfg.Agy.Enabled = true
		cfg.Agy.AdapterBin = adapterWrapper
		cfg.Agy.MaxConcurrentSessions = 2
		cfg.Agy.Env = map[string]string{
			"PATH":                    dir,
			agybridge.AgyBinaryEnvKey: agyPath,
		}
	})

	// Concurrent cold /api/app-server/config and /api/runtime/status?refresh=wait MUST BOTH report available!
	statusCh := make(chan runtimeStatusResponse, 1)
	configCh := make(chan appServerChannel, 1)
	go func() {
		rec := httptest.NewRecorder()
		req := authedRequest(t, http.MethodGet, "/api/runtime/status?refresh=wait", nil)
		req.RemoteAddr = "127.0.0.1:44123"
		handler.ServeHTTP(rec, req)
		var resp runtimeStatusResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
			t.Errorf("decode runtime status: %v body=%s", err, rec.Body.String())
		}
		statusCh <- resp
	}()
	go func() {
		rec := httptest.NewRecorder()
		req := authedRequest(t, http.MethodGet, "/api/app-server/config", nil)
		handler.ServeHTTP(rec, req)
		var cfgResp struct {
			Channels []appServerChannel `json:"channels"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &cfgResp); err != nil {
			t.Errorf("decode app-server config: %v body=%s", err, rec.Body.String())
		}
		var found appServerChannel
		for _, ch := range cfgResp.Channels {
			if ch.ID == appServerRuntimeAgyID {
				found = ch
				break
			}
		}
		configCh <- found
	}()

	ch := <-configCh
	resp := <-statusCh
	if !ch.GatewayAvailable || ch.Bridge == nil || ch.Bridge.Status != "ready" {
		t.Fatalf("expected config ready after 4.2s cold auth probe, got %+v", ch)
	}
	var agyStatus *runtimeAccountStatus
	for i := range resp.Runtimes {
		if resp.Runtimes[i].ID == "agy" {
			agyStatus = &resp.Runtimes[i]
			break
		}
	}
	if agyStatus == nil {
		t.Fatalf("expected agy entry in runtime status response, got %+v", resp.Runtimes)
	}
	if agyStatus.State != runtimeStateAvailable || agyStatus.Reason != "" {
		t.Fatalf("expected runtime status agy=available (not adapter_unavailable) after 4.2s cold probe, got %+v", *agyStatus)
	}
}

func TestB23Round5SpecialAndPercentLiteralPathsPreserveScopeAndWritability(t *testing.T) {
	root := t.TempDir()
	specialDir := filepath.Join(root, "边界 空格 & '引号'")
	literalPercentDir := filepath.Join(root, "foo%20bar")
	outsideDir := filepath.Join(root, "outside")
	for _, dir := range []string{specialDir, literalPercentDir, outsideDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}

	registry, err := projects.NewRegistry([]config.ProjectConfig{
		{ID: "proj-special", Name: "Special", Path: specialDir},
		{ID: "proj-literal-pct", Name: "LiteralPercent", Path: literalPercentDir},
	})
	if err != nil {
		t.Fatal(err)
	}
	router := &Router{
		projects:       registry,
		gatewayThreads: map[string]appServerGatewayAllowedThread{},
	}

	// Existing Chinese/space/&/quote and literal %20 registered projects resolve cleanly as writable (missing=false).
	for _, tc := range []struct {
		name string
		dir  string
		id   string
	}{
		{name: "chinese_special", dir: specialDir, id: "proj-special"},
		{name: "literal_percent20", dir: literalPercentDir, id: "proj-literal-pct"},
	} {
		scope, ok := router.gatewayScopeForPath(tc.dir)
		if !ok || scope.missing || scope.id != tc.id {
			t.Fatalf("%s: expected writable registered project scope %q, got ok=%v scope=%+v", tc.name, tc.id, ok, scope)
		}
	}

	// Gateway scope validation MUST remain strict: encoded traversal or outside paths are rejected.
	if _, ok := router.gatewayScopeForPath(filepath.Join(specialDir, "%2E%2E", "outside")); ok {
		t.Fatalf("expected percent-encoded traversal path to be rejected by strict gateway scope")
	}
	if _, ok := router.gatewayReadOnlyScopeForHistoryPath(outsideDir); ok {
		t.Fatalf("expected outside directory to be rejected by history scope")
	}

	// Global thread/list with normalized real paths marks both sessions writable (cwdMissing=false, canAcceptDirectInput=true).
	policy := &appServerGatewayPolicy{
		router:         router,
		runtimeID:      appServerRuntimeAgyID,
		pendingThreads: map[string]appServerGatewayPendingThreadRequest{},
		allowedThreads: map[string]appServerGatewayAllowedThread{},
	}
	payload, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"result": map[string]any{
			"data": []map[string]any{
				{
					"id":                   "thr-special",
					"cwd":                  specialDir,
					"cwdMissing":           false,
					"canAcceptDirectInput": true,
				},
				{
					"id":                   "thr-literal-pct",
					"cwd":                  literalPercentDir,
					"cwdMissing":           false,
					"canAcceptDirectInput": true,
				},
			},
			"nextCursor": nil,
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if policy.pendingThreads == nil {
		policy.pendingThreads = map[string]appServerGatewayPendingThreadRequest{}
	}
	if policy.allowedThreads == nil {
		policy.allowedThreads = map[string]appServerGatewayAllowedThread{}
	}
	var reqFrame struct {
		ID json.RawMessage `json:"id"`
	}
	_ = json.Unmarshal(payload, &reqFrame)
	if err := policy.rememberPendingThreadRequest(&reqFrame.ID, appServerGatewayPendingThreadRequest{
		method:          "thread/list",
		globalDiscovery: true,
	}); err != nil {
		t.Fatal(err)
	}
	rewritten, forward, policyErr := policy.observeUpstreamFrame(websocket.TextMessage, payload)
	if !forward || policyErr != nil {
		t.Fatalf("observeUpstreamFrame failed: forward=%v err=%+v", forward, policyErr)
	}
	for _, threadID := range []string{"thr-special", "thr-literal-pct"} {
		entry, ok := policy.allowedThread(threadID)
		if !ok || entry.cwdMissing || entry.readOnly || !entry.canAcceptDirectInput {
			t.Fatalf("expected thread %s to be writable and non-missing, got ok=%v %+v", threadID, ok, entry)
		}
	}
	var resp struct {
		Result struct {
			Data []struct {
				ID                   string `json:"id"`
				CWD                  string `json:"cwd"`
				CwdMissing           bool   `json:"cwdMissing"`
				CanAcceptDirectInput bool   `json:"canAcceptDirectInput"`
			} `json:"data"`
		} `json:"result"`
	}
	if err := json.Unmarshal(rewritten, &resp); err != nil {
		t.Fatal(err)
	}
	if len(resp.Result.Data) != 2 || resp.Result.Data[0].CwdMissing || !resp.Result.Data[0].CanAcceptDirectInput || resp.Result.Data[1].CWD != literalPercentDir {
		t.Fatalf("unexpected global list payload: %+v", resp.Result.Data)
	}
}

func TestAgyRuntimeQuotaCacheAndApply(t *testing.T) {
	router := &Router{}
	now := time.Now().UTC()

	// Unavailable snapshots must never be cached.
	router.storeAgyRuntimeQuota(0, &runtimeRateLimits{
		LimitID:           "agy",
		LimitName:         "Gemini",
		Availability:      "unavailable",
		UnavailableReason: "headless_statusline_unavailable",
	})
	if cached, read := router.agyRuntimeQuotaFor(0, now); cached != nil || read != agyQuotaFetch {
		t.Fatalf("expected unavailable quota not to be cached, got %+v", cached)
	}

	usedPrimary := 2.0
	durPrimary := int64(300)
	usedSecondary := 29.0
	durSecondary := int64(10080)
	available := &runtimeRateLimits{
		LimitID:      "agy",
		LimitName:    "Gemini",
		PlanType:     "Google AI Ultra",
		Availability: "available",
		Primary:      &runtimeRateLimitWindow{UsedPercent: &usedPrimary, WindowDurationMin: &durPrimary},
		Secondary:    &runtimeRateLimitWindow{UsedPercent: &usedSecondary, WindowDurationMin: &durSecondary},
	}
	router.storeAgyRuntimeQuota(0, available)
	afterStore := time.Now().UTC()
	cached, _ := router.agyRuntimeQuotaFor(0, afterStore)
	if cached == nil || cached.LimitName != "Gemini" || cached.Secondary == nil || *cached.Secondary.UsedPercent != 29 {
		t.Fatalf("expected cached Gemini quota, got %+v", cached)
	}

	status := runtimeAccountStatus{
		ID:      "agy",
		Title:   "Antigravity",
		Enabled: true,
		State:   runtimeStateAvailable,
	}
	applyAgyRuntimeQuota(&status, cached)
	if status.State != runtimeStateConnected || status.PlanType != "Google AI Ultra" || status.RateLimits == nil {
		t.Fatalf("expected connected status with plan and rate limits, got %+v", status)
	}

	// Expired cache returns nil.
	if expired, read := router.agyRuntimeQuotaFor(0, now.Add(runtimeStatusSuccessTTL+time.Second)); expired != nil || read != agyQuotaFetch {
		t.Fatalf("expected expired cache to return nil, got %+v", expired)
	}
}

func TestAgyModelsSuspensionPersistsUntilManualRecheckOrProfileChange(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapter := writeFakeAgyAdapterScript(t, dir)
	bin := filepath.Join(dir, "fake-agy")
	t.Setenv(agybridge.AgyBinaryEnvKey, bin)
	script := `#!/bin/sh
printf '%s\n' "$1" >> "$0.calls"
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
if [ "$2" = "recovered-profile" ] || [ -f "$0.recovered" ]; then exit 0; fi
echo "This service has been disabled in this account for violation of Terms of Service." >&2
exit 1
`
	if err := os.WriteFile(bin, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	r := &Router{cfg: config.Config{Agy: config.AgyConfig{
		Enabled: true, AdapterBin: adapter, Env: map[string]string{"PATH": dir},
	}}}
	first := r.currentAgyAdapterProbe()
	const wantDenial = "This service has been disabled in this account for violation of Terms of Service."
	if first.Healthy || first.Status != "agy_auth_unknown" || first.Error != wantDenial || !first.suspended {
		t.Fatalf("the models suspension must preserve main CLI first-line error and set internal suspension, got %+v", first)
	}
	r.agyProbe.CheckedAt = time.Now().Add(-time.Hour)
	r.agyAuth.checkedAt = r.agyProbe.CheckedAt
	for range 3 {
		if r.currentAgyAdapterProbe().Healthy {
			t.Fatal("a background request retried the suspended account")
		}
	}
	if calls, err := os.ReadFile(bin + ".calls"); err != nil || string(calls) != "--version\nmodels\n" {
		t.Fatal("background reads must reuse the suspension without invoking the fake CLI")
	}
	if err := os.WriteFile(bin+".recovered", nil, 0o600); err != nil {
		t.Fatal(err)
	}
	r.runtimeStatus = newRuntimeStatusSnapshotCache(func(ctx context.Context) runtimeStatusResponse {
		r.currentAgyAdapterProbeFor(ctx, setup.NewRuntimeDiscovery(), agyRuntimeProbeMode(ctx))
		return runtimeStatusResponse{}
	}, func() runtimeStatusResponse { return runtimeStatusResponse{} })
	t.Cleanup(r.runtimeStatus.Close)
	req := httptest.NewRequest(http.MethodGet, "/api/runtime/status?refresh=wait", nil)
	req.RemoteAddr = "127.0.0.1:1234"
	recorder := httptest.NewRecorder()
	r.runtimeStatusHandler(recorder, req)
	recovered := r.currentAgyAdapterProbe()
	if recorder.Code != http.StatusOK || !recovered.Healthy || recovered.suspended || recovered.generation == first.generation {
		t.Fatal("the manual refresh must allow a new probe generation")
	}
	r.observeAgyAdapterStderr(recovered, agyAccountSuspendedLine+"0")
	r.cfg.Agy.Env[agybridge.AgyAppDataDirEnvKey] = "recovered-profile"
	if changed := r.currentAgyAdapterProbe(); !changed.Healthy || changed.suspended || changed.generation == recovered.generation {
		t.Fatal("switching profiles must allow a new probe generation")
	}
	r.observeAgyAdapterStderr(recovered, agyAccountSuspendedLine+"0")
	if cur := r.currentAgyAdapterProbe(); !cur.Healthy || cur.suspended {
		t.Fatal("stderr from the previous profile must be ignored")
	}
}

func TestAgyAdapterSuspensionPreservesCachedQuotaAndRejectsLateResults(t *testing.T) {
	account := agyAccountKey{path: "fake-agy", config: "test"}
	probe := agyAdapterProbe{account: account, generation: 1, Status: "ready", Healthy: true}
	r := &Router{
		cfg:     config.Config{Agy: config.AgyConfig{Enabled: true}},
		agyAuth: agyAuthProbeCache{account: account, generation: 1, state: agybridge.AgyAuthSignedIn},
	}
	r.setAgyAdapterProbe(probe)
	usedPrimary := 20.0
	quota := &runtimeRateLimits{
		LimitID:      "agy",
		LimitName:    "Gemini",
		Availability: "available",
		PlanType:     "Google AI Ultra",
		Primary:      &runtimeRateLimitWindow{UsedPercent: &usedPrimary},
	}
	r.storeAgyRuntimeQuota(probe.generation, quota)
	captureResidentAdapterStderr("agy-adapter", "Antigravity adapter", strings.NewReader(agyAccountSuspendedLine+"0\n"), nil, r.agyAdapterStderrConsumer(probe))
	if got := r.setAgyAdapterProbe(probe); !got.Healthy || got.Status != "ready" || got.Error != "" || !got.suspended {
		t.Fatalf("ACP/usage suspension must preserve main ready status while keeping internal suspension signal, got %+v", got)
	}
	// 同代次已缓存的额度保留与 main 一致，但停用后晚到的额度写入必须被拒绝。
	late := *quota
	late.PlanType = "late plan"
	r.storeAgyRuntimeQuota(probe.generation, &late)
	if cached, read := r.agyRuntimeQuotaFor(probe.generation, time.Now()); cached != quota || read == agyQuotaFetch {
		t.Fatal("suspended status must retain the previous quota without fetching or accepting late writes")
	}
	r.resetAgyAuthLocked(account)
	newGeneration := r.agyAuth.generation
	if cached, read := r.agyRuntimeQuotaFor(probe.generation, time.Now()); cached != nil || read != agyQuotaUseSnapshot {
		t.Fatal("resetting generation must clear cached quota from the previous generation")
	}
	r.observeAgyAdapterStderr(probe, agyAccountSuspendedLine+"0")
	if r.agyAuth.suspended || r.storeAgyRuntimeQuota(probe.generation, quota) {
		t.Fatal("results from the old generation must be ignored after recheck")
	}
	r.observeAgyAdapterStderr(probe, agyAccountSuspendedLine+strconv.FormatUint(newGeneration, 10))
	if !r.agyAuth.suspended {
		t.Fatal("the resident adapter must be able to report suspension again after recheck")
	}
}

func TestAgyACPOrUsageSuspensionMatchesMainPublicResponses(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	quotaCalls := filepath.Join(dir, "quota.calls")
	adapter := writeTestBridge(t, `while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":1,"result":{"userAgent":"mimi-agy-adapter/0.1.0"}}\n'
      ;;
    *'"method":"account/rateLimits/read"'*)
      echo read >> "$MIMI_TEST_QUOTA_CALLS"
      printf '{"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"limitId":"agy","limitName":"Gemini","planType":"Google AI Ultra","availability":"available","primary":{"usedPercent":15,"windowDurationMins":300}}}}\n'
      ;;
    *'"method":"mimi/internal/agy/account-probe"'*'"quotaOnly":true'*)
      printf '{"id":2,"result":{}}\n'
      ;;
    *'"method":"mimi/internal/agy/account-probe"'*)
      printf '{"jsonrpc":"2.0","id":1,"result":{"generation":1}}\n'
      ;;
    *'"method":"mimi/internal/attach"'*)
      printf '{"jsonrpc":"2.0","method":"mimi/internal/attached","params":{"kind":"resumed","currentSeq":0,"floorSeq":0}}\n'
      ;;
  esac
done
`)
	for suffix, content := range map[string]string{
		".version":      "mimi-agy-adapter 0.1.0",
		".capabilities": `{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize","thread/list","thread/start","turn/start","model/list","account/rateLimits/read"],"fullAccess":true,"agy":{"minimumVersion":"1.5.0"}}`,
	} {
		if err := os.WriteFile(adapter+suffix, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	bin := filepath.Join(dir, "fake-agy")
	t.Setenv(agybridge.AgyBinaryEnvKey, bin)
	if err := os.WriteFile(bin, []byte("#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$0.calls\"\nif [ \"$1\" = \"--version\" ]; then echo \"1.5.14\"; exit 0; fi\necho \"gemini-4-neon-high\"\nexit 0\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	r := &Router{
		upgrader:   websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }},
		agyAdapter: newAgyAdapterSupervisor(),
		cfg: config.Config{Agy: config.AgyConfig{
			Enabled:               true,
			AdapterBin:            adapter,
			MaxConcurrentSessions: 2,
			Env:                   map[string]string{"PATH": dir, "MIMI_TEST_QUOTA_CALLS": quotaCalls},
		}},
	}
	t.Cleanup(r.agyAdapter.shutdown)

	// 基线（等价于 main 健康探测结果）：config=ready、runtime/status=connected+额度+套餐、WS 正常握手。
	req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:8787/api/config", nil)
	baselineChannel := r.agyChannelConfig(req)
	baselineStatus := r.probeAgyRuntime(t.Context())
	if baselineStatus.State != runtimeStateConnected || baselineStatus.PlanType != "Google AI Ultra" || baselineStatus.RateLimits == nil || baselineStatus.RateLimits.Primary == nil {
		t.Fatalf("expected healthy baseline connected status with plan and quota, got %+v", baselineStatus)
	}
	r.runtimeStatus = newRuntimeStatusSnapshotCache(func(ctx context.Context) runtimeStatusResponse {
		now := time.Now().UTC()
		// 测试重新计算普通 GET 的快照，避免 Refresh 把它变成账户手动复查。
		probeCtx := context.WithValue(ctx, runtimeStatusManualRefreshKey{}, false)
		return runtimeStatusResponse{CheckedAt: &now, Runtimes: []runtimeAccountStatus{r.probeAgyRuntime(probeCtx)}}
	}, func() runtimeStatusResponse { return runtimeStatusResponse{} })
	t.Cleanup(r.runtimeStatus.Close)
	readRuntimeStatusHTTP := func() runtimeStatusResponse {
		rec := httptest.NewRecorder()
		statusReq := httptest.NewRequest(http.MethodGet, "/api/runtime/status?refresh=wait", nil)
		statusReq.RemoteAddr = "127.0.0.1:1234"
		// 先用 cached Snapshot 对照序列化行为。
		statusReq.URL.RawQuery = ""
		r.runtimeStatusHandler(rec, statusReq)
		if rec.Code != http.StatusOK {
			t.Fatalf("unexpected runtime/status code=%d body=%s", rec.Code, rec.Body.String())
		}
		var out runtimeStatusResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatalf("decode runtime/status: %v", err)
		}
		return out
	}
	// 先填充一次 runtimeStatus 缓存快照，并记录停用前的外部调用基线。
	_ = r.runtimeStatus.Refresh(t.Context())
	baselineHTTP := readRuntimeStatusHTTP()
	modelsCallsBefore, err := os.ReadFile(bin + ".calls")
	if err != nil {
		t.Fatal(err)
	}
	quotaCallsBefore, err := os.ReadFile(quotaCalls)
	if err != nil {
		t.Fatal(err)
	}

	// 仅收到 ACP / usage 停用信号（models 仍正常）。
	probe := r.agyAdapterProbeSnapshot()
	r.agyMu.Lock()
	r.agyRuntimeQuotaCheckedAt = time.Now().Add(-2 * runtimeStatusSuccessTTL)
	r.agyMu.Unlock()
	r.observeAgyAdapterStderr(probe, agyAccountSuspendedLine+"0")
	if !r.agyAuth.suspended {
		t.Fatal("expected host internal suspension signal to be recorded")
	}

	// 1) config 响应必须与 main/基线完全一致。
	suspendedChannel := r.agyChannelConfig(req)
	if suspendedChannel.GatewayAvailable != baselineChannel.GatewayAvailable ||
		suspendedChannel.Bridge == nil || baselineChannel.Bridge == nil ||
		*suspendedChannel.Bridge != *baselineChannel.Bridge {
		t.Fatalf("config channel must match main on ACP/usage-only suspension: got %+v want %+v", suspendedChannel, baselineChannel)
	}

	// 2) 即使宿主额度缓存已过期，也保留 main 在 /usage 失败时回退的额度和套餐。
	_ = r.runtimeStatus.Refresh(t.Context())
	suspendedHTTP := readRuntimeStatusHTTP()
	if len(suspendedHTTP.Runtimes) != 1 || len(baselineHTTP.Runtimes) != 1 {
		t.Fatalf("unexpected runtime status entries: got=%+v baseline=%+v", suspendedHTTP.Runtimes, baselineHTTP.Runtimes)
	}
	gotHTTPJSON, _ := json.Marshal(suspendedHTTP.Runtimes[0])
	wantHTTPJSON, _ := json.Marshal(baselineHTTP.Runtimes[0])
	if string(gotHTTPJSON) != string(wantHTTPJSON) {
		t.Fatalf("runtime/status HTTP serialization must match main: got=%s want=%s", gotHTTPJSON, wantHTTPJSON)
	}
	suspendedProbeStatus := r.probeAgyRuntime(t.Context())
	gotProbeJSON, _ := json.Marshal(suspendedProbeStatus)
	wantProbeJSON, _ := json.Marshal(baselineStatus)
	if string(gotProbeJSON) != string(wantProbeJSON) {
		t.Fatalf("probeAgyRuntime must match main with cached quota: got=%s want=%s", gotProbeJSON, wantProbeJSON)
	}

	// 3) 无额度缓存时，probeAgyRuntime 返回与 main /usage 不可用一致的 available + unavailable 额度对象，且不触发新的 account/rateLimits/read。
	r.agyMu.Lock()
	r.agyRuntimeQuota = nil
	r.agyRuntimeQuotaCheckedAt = time.Time{}
	r.agyMu.Unlock()
	noCacheStatus := r.probeAgyRuntime(t.Context())
	if noCacheStatus.State != runtimeStateAvailable || noCacheStatus.Reason != "" ||
		noCacheStatus.RateLimits == nil || noCacheStatus.RateLimits.Availability != "unavailable" ||
		noCacheStatus.RateLimits.UnavailableReason != "headless_statusline_unavailable" {
		t.Fatalf("expected main-compatible unavailable rate limits when uncached, got %+v", noCacheStatus)
	}
	if rawQuotaCalls, err := os.ReadFile(quotaCalls); err != nil || string(rawQuotaCalls) != string(quotaCallsBefore) {
		t.Fatalf("expected no extra account/rateLimits/read after suspension, before=%q after=%q err=%v", string(quotaCallsBefore), string(rawQuotaCalls), err)
	}
	if rawModelsCalls, err := os.ReadFile(bin + ".calls"); err != nil || string(rawModelsCalls) != string(modelsCallsBefore) {
		t.Fatalf("expected no extra models invocation after suspension, before=%q after=%q err=%v", string(modelsCallsBefore), string(rawModelsCalls), err)
	}

	// 4) 新建 WebSocket 握手必须与 main 一致继续建连并完成 initialize，不得返回 AGY_ADAPTER_UNAVAILABLE。
	server := httptest.NewServer(http.HandlerFunc(r.appServerAgyGatewayWS))
	t.Cleanup(server.Close)
	wsURL := "ws" + strings.TrimPrefix(server.URL, "http")
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("dial agy ws: %v", err)
	}
	defer conn.Close()
	if err := conn.WriteMessage(websocket.TextMessage, []byte(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`)); err != nil {
		t.Fatalf("write initialize over ws: %v", err)
	}
	_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	_, payload, err := conn.ReadMessage()
	if err != nil {
		t.Fatalf("read ws initialize response: %v", err)
	}
	if strings.Contains(string(payload), "AGY_ADAPTER_UNAVAILABLE") || !strings.Contains(string(payload), `"userAgent":"mimi-agy-adapter/0.1.0"`) {
		t.Fatalf("expected main-compatible WS handshake to succeed without AGY_ADAPTER_UNAVAILABLE, got %s", string(payload))
	}
}

func TestAgySuspensionSurvivesCancelTimeoutAndTransientCLIMissing(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapter := writeFakeAgyAdapterScript(t, dir)
	bin := filepath.Join(dir, "fake-agy")
	t.Setenv(agybridge.AgyBinaryEnvKey, bin)
	script := `#!/bin/sh
printf '%s\n' "$1" >> "$0.calls"
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
if [ -f "$0.recovered" ]; then echo "gemini-4-neon-high"; exit 0; fi
echo "This service has been disabled in this account for violation of Terms of Service." >&2
exit 1
`
	if err := os.WriteFile(bin, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	r := &Router{cfg: config.Config{Agy: config.AgyConfig{
		Enabled: true, AdapterBin: adapter, Env: map[string]string{"PATH": dir},
	}}}
	first := r.currentAgyAdapterProbe()
	if !first.suspended || first.Status != "agy_auth_unknown" {
		t.Fatalf("expected initial suspended probe, got %+v", first)
	}

	// 1) 取消的探测不得清空停用缓存，也不得改为 agy_missing。
	canceledCtx, cancel := context.WithCancel(t.Context())
	cancel()
	afterCancel := r.currentAgyAdapterProbeFor(canceledCtx, setup.NewRuntimeDiscovery(), agyProbePairing)
	if !afterCancel.suspended || afterCancel.Status != "agy_auth_unknown" || !r.agyAuth.suspended {
		t.Fatalf("canceled probe must keep suspension cache intact, got probe=%+v auth=%+v", afterCancel, r.agyAuth)
	}

	// 2) 超时的文件系统检查不得清空停用缓存，也不得改为 agy_missing。
	slowDiscovery := setup.NewRuntimeDiscovery()
	releaseStat := make(chan struct{})
	defer close(releaseStat)
	slowDiscovery.Stat = func(string) (os.FileInfo, error) {
		<-releaseStat
		return nil, os.ErrNotExist
	}
	timeoutCtx, cancelTimeout := context.WithTimeout(t.Context(), 30*time.Millisecond)
	defer cancelTimeout()
	afterTimeout := r.currentAgyAdapterProbeFor(timeoutCtx, slowDiscovery, agyProbePairing)
	if !afterTimeout.suspended || afterTimeout.Status != "agy_auth_unknown" || !r.agyAuth.suspended {
		t.Fatalf("timed out probe must keep suspension cache intact, got probe=%+v auth=%+v", afterTimeout, r.agyAuth)
	}

	// 3) CLI 短暂消失后放回，后台探测不得清空停用缓存或重跑 models。
	backup := bin + ".gone"
	if err := os.Rename(bin, backup); err != nil {
		t.Fatal(err)
	}
	missing := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeCached)
	if missing.Status != "agy_missing" || !r.agyAuth.suspended {
		t.Fatalf("transient missing CLI should report agy_missing while preserving suspension cache, got probe=%+v auth=%+v", missing, r.agyAuth)
	}
	if err := os.WriteFile(bin+".recovered", nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(backup, bin); err != nil {
		t.Fatal(err)
	}
	restored := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeCached)
	if !restored.suspended || restored.Healthy || restored.Status != "agy_auth_unknown" || !r.agyAuth.suspended {
		t.Fatalf("restoring CLI must retain suspension without background recovery, got probe=%+v auth=%+v", restored, r.agyAuth)
	}
	callsRaw, err := os.ReadFile(bin + ".calls")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(string(callsRaw), "models\n") != 1 {
		t.Fatalf("expected no extra models invocation after cancel/timeout/transient missing, got %q", string(callsRaw))
	}

	// 4) 显式复查后才真正解除停用并推进新代次。
	recovered := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
	if !recovered.Healthy || recovered.suspended || recovered.generation <= first.generation {
		t.Fatalf("manual recheck must recover and advance generation, got %+v (first=%+v)", recovered, first)
	}
}

func TestAgyManualRecheckResyncsDesyncedResidentAdapter(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	requests := filepath.Join(dir, "requests")
	// 模拟常驻适配器已停用且代次超前（如代次 9），宿主侧因失步尚未标记停用。
	adapter := writeTestBridge(t, `IFS= read -r request
printf '%s\n' "$request" >> "$MIMI_TEST_REQUESTS"
printf '{"id":1,"result":{"generation":9}}\n'
`)
	for suffix, content := range map[string]string{
		".version":      "mimi-agy-adapter 0.1.0",
		".capabilities": `{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize"],"agy":{"minimumVersion":"1.5.0"}}`,
	} {
		if err := os.WriteFile(adapter+suffix, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	bin := filepath.Join(dir, "fake-agy")
	t.Setenv(agybridge.AgyBinaryEnvKey, bin)
	if err := os.WriteFile(bin, []byte("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"1.5.14\"; exit 0; fi\necho \"gemini-4-neon-high\"\nexit 0\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	r := &Router{agyAdapter: newAgyAdapterSupervisor(), cfg: config.Config{Agy: config.AgyConfig{
		Enabled: true, AdapterBin: adapter, Env: map[string]string{"PATH": dir, "MIMI_TEST_REQUESTS": requests},
	}}}
	t.Cleanup(r.agyAdapter.shutdown)

	before := r.currentAgyAdapterProbe()
	if !before.Healthy || before.suspended {
		t.Fatalf("expected initial healthy probe, got %+v", before)
	}
	if _, err := r.ensureAgyAdapter(adapter, before); err != nil {
		t.Fatalf("start fake adapter: %v", err)
	}

	// 宿主此时 r.agyAuth.suspended == false，显式刷新仍必须推送正代次并与常驻适配器同步到新代次 9。
	after := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
	if !after.Healthy || after.suspended || after.generation != 9 || r.agyAuth.generation != 9 {
		t.Fatalf("manual refresh must sync desynced adapter generation to 9, got probe=%+v auth=%+v", after, r.agyAuth)
	}
	raw, err := os.ReadFile(requests)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"method":"mimi/internal/agy/account-probe"`) ||
		!strings.Contains(string(raw), `"suspended":false`) ||
		strings.Contains(string(raw), `"generation":0`) {
		t.Fatalf("manual refresh must send a positive generation to resident adapter, got %s", string(raw))
	}
	// 同步到新代次 9 后，适配器再次使用代次 9 上报停用时宿主必须正确识别。
	r.observeAgyAdapterStderr(before, agyAccountSuspendedLine+"9")
	if !r.agyAuth.suspended {
		t.Fatal("host must accept suspension signal on synced generation 9")
	}
}

func TestAgyHealthyTransientCLIMissingPreservesResidentAdapterGeneration(t *testing.T) {
	r := newAgySuspensionTestRouter(t, `if IFS= read -r line; then
  printf 'mimi-agy-account-suspended %s\n' "$MIMI_INTERNAL_AGY_ACCOUNT_GENERATION" >&2
fi
`, map[string]string{})
	bin := r.cfg.Agy.Env[agybridge.AgyBinaryEnvKey]
	script := `#!/bin/sh
printf '%s\n' "$1" >> "$0.calls"
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
echo "gemini-4-neon-high"
exit 0
`
	if err := os.WriteFile(bin, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	initial := r.currentAgyAdapterProbe()
	if !initial.Healthy || initial.suspended || initial.generation == 0 {
		t.Fatalf("expected initial healthy probe with positive generation, got %+v", initial)
	}
	if _, err := r.ensureAgyAdapter(initial.Path, initial); err != nil {
		t.Fatalf("start fake adapter: %v", err)
	}
	startedAt := r.agyAdapter.runningSince()

	// 健康时 CLI 短暂移走再放回，同一账户恢复前后的代次必须保持一致。
	backup := bin + ".gone"
	if err := os.Rename(bin, backup); err != nil {
		t.Fatal(err)
	}
	missing := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeCached)
	if missing.Status != "agy_missing" || missing.Healthy {
		t.Fatalf("expected agy_missing while CLI is absent, got %+v", missing)
	}
	if err := os.Rename(backup, bin); err != nil {
		t.Fatal(err)
	}
	restored := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeCached)
	if !restored.Healthy || restored.suspended || restored.generation != initial.generation {
		t.Fatalf("restoring same CLI must keep generation %d, got %+v", initial.generation, restored)
	}

	if _, err := r.ensureAgyAdapter(restored.Path, restored); err != nil {
		t.Fatalf("reuse fake adapter: %v", err)
	}
	if running := r.agyAdapter.runningSince(); startedAt == nil || running == nil || !running.Equal(*startedAt) {
		t.Fatalf("expected to reuse the running adapter, started at %v before and %v after", startedAt, running)
	}
	conn, _, err := r.agyAdapter.dial()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, err := fmt.Fprintln(conn, "emit suspension"); err != nil {
		t.Fatal(err)
	}
	waitForBootTest(t, "resident agy adapter suspension report", func() bool {
		return r.agyAdapterProbeSnapshot().suspended
	})

	// 收到停用信号后，后台探测不得继续调用 models。
	r.agyMu.Lock()
	r.agyProbe.CheckedAt = time.Now().Add(-time.Hour)
	r.agyAuth.checkedAt = r.agyProbe.CheckedAt
	r.agyMu.Unlock()
	callsBefore, err := os.ReadFile(bin + ".calls")
	if err != nil {
		t.Fatal(err)
	}
	for range 3 {
		if got := r.currentAgyAdapterProbe(); !got.suspended {
			t.Fatalf("background probe must retain internal suspension, got %+v", got)
		}
	}
	callsAfter, err := os.ReadFile(bin + ".calls")
	if err != nil {
		t.Fatal(err)
	}
	if string(callsAfter) != string(callsBefore) {
		t.Fatalf("background probes must not invoke models after suspension: before=%q after=%q", string(callsBefore), string(callsAfter))
	}
}

func TestAgyManualRefreshSyncRPCFailureDoesNotPublishHealthyResult(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	// initialize 正常，但账户同步需要适配器确认。
	adapter := writeTestBridge(t, `IFS= read -r request
case "$request" in
  *'"method":"initialize"'*)
    printf '{"id":1,"result":{"userAgent":"fixture"}}\n'
    IFS= read -r initialized
    ;;
  *'"method":"mimi/internal/agy/account-probe"'*)
    if [ -f "$MIMI_TEST_SYNC_READY" ]; then
      printf '{"id":1,"result":{"generation":2}}\n'
    else
      printf '{"id":1,"error":{"code":-32603,"message":"sync failed"}}\n'
    fi
    ;;
esac
`)
	for suffix, content := range map[string]string{
		".version":      "mimi-agy-adapter 0.1.0",
		".capabilities": `{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize"],"agy":{"minimumVersion":"1.5.0"}}`,
	} {
		if err := os.WriteFile(adapter+suffix, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	bin := filepath.Join(dir, "fake-agy")
	t.Setenv(agybridge.AgyBinaryEnvKey, bin)
	if err := os.WriteFile(bin, []byte("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"1.5.14\"; exit 0; fi\necho \"gemini-4-neon-high\"\nexit 0\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	syncReady := filepath.Join(dir, "sync-ready")
	r := &Router{agyAdapter: newAgyAdapterSupervisor(), cfg: config.Config{Agy: config.AgyConfig{
		Enabled: true, AdapterBin: adapter, Env: map[string]string{"PATH": dir, "MIMI_TEST_SYNC_READY": syncReady},
	}}}
	t.Cleanup(r.agyAdapter.shutdown)

	initial := r.currentAgyAdapterProbe()
	if !initial.Healthy || initial.suspended {
		t.Fatalf("expected initial healthy probe, got %+v", initial)
	}
	if _, err := r.ensureAgyAdapter(adapter, initial); err != nil {
		t.Fatalf("start fake adapter: %v", err)
	}
	var pairingRow runtimeAccountStatus
	if !r.pairingAgyStatus(t.Context(), explicitPairing, &pairingRow) {
		t.Fatal("healthy models and initialize must admit pairing as on main")
	}
	pairingRow.ID = appServerRuntimeAgyID

	// 1) 宿主尚未判停时，显式刷新同步 RPC 失败不得发布健康结果，也不得换代。
	afterUnsuspendedFail := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
	if afterUnsuspendedFail.Healthy || afterUnsuspendedFail.Status != "agy_auth_unknown" || r.agyAuth.generation != initial.generation {
		t.Fatalf("manual refresh RPC failure while unsuspended must not publish healthy result or advance generation, got probe=%+v auth=%+v", afterUnsuspendedFail, r.agyAuth)
	}
	oldEvidenceAccepted := r.pairingAgySnapshotValid(pairingRow)
	newProbeAccepted := r.pairingAgy(t.Context(), explicitPairing)
	if oldEvidenceAccepted || newProbeAccepted {
		t.Error("pairing must reject both old evidence and a new models observation while adapter sync is unconfirmed")
	}
	if err := os.WriteFile(syncReady, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	afterSync := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
	if !afterSync.Healthy || !r.pairingAgy(t.Context(), explicitPairing) {
		t.Fatal("a confirmed sync must restore the healthy pairing result")
	}
	if err := os.Remove(syncReady); err != nil {
		t.Fatal(err)
	}

	// 2) 宿主已判停时，显式刷新同步 RPC 失败不得发布健康结果、不得解除停用、不得换代。
	r.observeAgyAdapterStderr(afterSync, agyAccountSuspendedLine+"0")
	if !r.agyAuth.suspended {
		t.Fatal("expected suspension to be recorded")
	}
	afterSuspendedFail := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual)
	if afterSuspendedFail.Healthy || !afterSuspendedFail.suspended || !r.agyAuth.suspended || r.agyAuth.generation != afterSync.generation {
		t.Fatalf("manual refresh RPC failure while suspended must keep suspension and not publish healthy result, got probe=%+v auth=%+v", afterSuspendedFail, r.agyAuth)
	}
}

func TestAgyModelsSuspensionRetriesMissedPauseAndRechecksRunningAdapter(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	steps := filepath.Join(dir, "steps")
	adapter := writeTestBridge(t, `IFS= read -r request
case "$request" in
  *'"method":"mimi/internal/agy/account-probe"'*'"suspended":true'*)
    if [ ! -f "$MIMI_TEST_STEPS" ]; then
      echo missed >> "$MIMI_TEST_STEPS"
      exit 0
    fi
    echo pause >> "$MIMI_TEST_STEPS"
    ;;
  *'"method":"mimi/internal/agy/account-probe"'*'"suspended":false'*) echo recheck >> "$MIMI_TEST_STEPS" ;;
  *) exit 1 ;;
esac
printf '{"id":1,"result":{}}\n'
`)
	for suffix, content := range map[string]string{
		".version":      "mimi-agy-adapter 0.1.0",
		".capabilities": `{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize"],"agy":{"minimumVersion":"1.5.0"}}`,
	} {
		if err := os.WriteFile(adapter+suffix, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	bin := filepath.Join(dir, "fake-agy")
	t.Setenv(agybridge.AgyBinaryEnvKey, bin)
	if err := os.WriteFile(bin, []byte(`#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
if [ ! -f "$0.suspended" ]; then exit 0; fi
echo "This service has been disabled in this account for violation of Terms of Service." >&2
exit 1
`), 0o700); err != nil {
		t.Fatal(err)
	}
	r := &Router{agyAdapter: newAgyAdapterSupervisor(), cfg: config.Config{Agy: config.AgyConfig{
		Enabled: true, AdapterBin: adapter, Env: map[string]string{"PATH": dir, "MIMI_TEST_STEPS": steps},
	}}}
	t.Cleanup(r.agyAdapter.shutdown)
	before := r.currentAgyAdapterProbe()
	if !before.Healthy {
		t.Fatal("fake account must start healthy")
	}
	if _, err := r.ensureAgyAdapter(adapter, before); err != nil {
		t.Fatal("could not start the fake adapter")
	}
	if err := os.WriteFile(bin+".suspended", nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if after := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbePairing); after.Healthy || after.Status != "agy_auth_unknown" {
		t.Fatal("models must pause an already running adapter")
	}
	if after := r.currentAgyAdapterProbe(); !after.suspended {
		t.Fatal("the next observation must retain suspension and retry the missed pause")
	}
	if err := os.Remove(bin + ".suspended"); err != nil {
		t.Fatal(err)
	}
	if after := r.currentAgyAdapterProbeFor(t.Context(), setup.NewRuntimeDiscovery(), agyProbeManual); !after.Healthy || after.generation == before.generation {
		t.Fatal("manual refresh must activate a new generation on the running adapter")
	}
	if raw, err := os.ReadFile(steps); err != nil || string(raw) != "missed\npause\nrecheck\n" {
		t.Fatalf("the resident adapter must receive the retried pause and the manual recheck: %q, %v", raw, err)
	}
}

func TestAgyCannotUseCodexReviewAutoTitleOrHostRecheck(t *testing.T) {
	policy, _ := newInboundPolicyForTest(t, appServerRuntimeAgyID)
	for _, method := range []string{"review/start", agyAccountProbeMethod} {
		payload := []byte(fmt.Sprintf(`{"id":1,"method":%q,"params":{"threadId":"allowed","source":"codex","clientInfo":{"name":"mimi_remote_mac_status"}}}`, method))
		if _, err := policy.validateClientFrame(websocket.TextMessage, payload); err == nil || !strings.Contains(err.message, "method 不允许") {
			t.Fatalf("the agy route must reject %s regardless of claimed source", method)
		}
	}
	if !(&appServerGatewayPolicy{runtimeID: appServerRuntimeCodexID}).methodAllowed("review/start") {
		t.Fatal("review must remain on the Codex route")
	}
	generator := newCodexAutoThreadTitleGenerator(&Router{})
	title, updated, err := generator.GenerateAndSet(t.Context(), autoThreadTitleRequest{RuntimeID: appServerRuntimeAgyID})
	if !autoThreadTitleRuntimeSupported(appServerRuntimeCodexID) || title != "" || updated || err != nil {
		t.Fatal("agy must not start the Codex automatic title path")
	}
}

func TestColdAgyStatusInspectsFailingShimOnce(t *testing.T) {
	dir := t.TempDir()
	adapter := writeFakeAgyAdapterScript(t, dir)
	shim := filepath.Join(dir, "agy")
	if err := os.WriteFile(shim, []byte("#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$0.calls\"\nexit 1\n"), 0700); err != nil {
		t.Fatal(err)
	}
	r := &Router{cfg: config.Config{Agy: config.AgyConfig{Enabled: true, AdapterBin: adapter, Env: map[string]string{agybridge.AgyBinaryEnvKey: shim}}}}
	for range 2 {
		if got := r.currentAgyAdapterProbe(); got.Status != "agy_missing" || got.Healthy {
			t.Fatalf("failed shim status: %+v", got)
		}
	}
	if calls, err := os.ReadFile(shim + ".calls"); err != nil || string(calls) != "--version\n" {
		t.Fatalf("version calls across cold and cached reads: %q, %v", calls, err)
	}
}

func TestAgyPreserveThreadPermissionsCapabilityAndPolicyValidation(t *testing.T) {
	dir := t.TempDir()
	registry, err := projects.NewRegistry([]config.ProjectConfig{{ID: "proj-1", Name: "Repo", Path: dir}})
	if err != nil {
		t.Fatalf("new registry: %v", err)
	}
	fakeAgyBin, err := os.Executable()
	if err != nil {
		t.Fatalf("resolve test executable: %v", err)
	}
	router := &Router{
		cfg: config.Config{
			Projects: []config.ProjectConfig{{ID: "proj-1", Name: "Repo", Path: dir}},
			Agy: config.AgyConfig{
				Enabled: true,
				Env: map[string]string{
					agybridge.AgyBinaryEnvKey: fakeAgyBin,
				},
			},
		},
		projects:   registry,
		agyAdapter: newAgyAdapterSupervisor(),
	}

	// 旧版适配器未声明 preserveThreadPermissions：channel 不暴露该能力，网关拒绝 mimiPreserveThreadPermissions。
	router.setAgyAdapterProbe(agyAdapterProbe{
		Status:    "ready",
		Path:      "/opt/mimi/mimi-agy-adapter",
		Version:   "0.1.0",
		Healthy:   true,
		CheckedAt: time.Now().UTC(),
		Capabilities: &agybridge.AdapterCapabilities{
			Name:       "mimi-agy-adapter",
			Version:    "0.1.0",
			Methods:    []string{"initialize", "thread/resume", "turn/start"},
			FullAccess: true,
		},
	})
	req := httptest.NewRequest("GET", "http://127.0.0.1:8787/api/app-server/config", nil)
	if ch := router.agyChannelConfig(req); ch.Capabilities.PreserveThreadPermissions {
		t.Fatalf("legacy adapter without capability must not advertise preserve_thread_permissions")
	}
	if _, err := router.validateGatewayPolicyParams(appServerRuntimeAgyID, "turn/start", map[string]any{
		"threadId":                            "thr-agy-1",
		"cwd":                                 dir,
		"input":                               []any{map[string]any{"type": "text", "text": "hi"}},
		gatewayPreserveThreadPermissionsParam: true,
	}); err == nil {
		t.Fatalf("expected legacy agy adapter to reject mimiPreserveThreadPermissions")
	}

	// 新版适配器声明 preserveThreadPermissions：channel 开放能力，thread/resume 与 turn/start 放行并剥离覆盖参数。
	router.setAgyAdapterProbe(agyAdapterProbe{
		Status:    "ready",
		Path:      "/opt/mimi/mimi-agy-adapter",
		Version:   "0.1.0",
		Healthy:   true,
		CheckedAt: time.Now().UTC(),
		Capabilities: &agybridge.AdapterCapabilities{
			Name:                      "mimi-agy-adapter",
			Version:                   "0.1.0",
			Methods:                   []string{"initialize", "thread/resume", "turn/start"},
			FullAccess:                true,
			PreserveThreadPermissions: true,
		},
	})
	if ch := router.agyChannelConfig(req); !ch.Capabilities.PreserveThreadPermissions {
		t.Fatalf("modern adapter must advertise preserve_thread_permissions")
	}
	for _, method := range []string{"thread/resume", "turn/start"} {
		params := map[string]any{
			"threadId":                            "thr-agy-1",
			"cwd":                                 dir,
			gatewayPreserveThreadPermissionsParam: true,
		}
		if method == "turn/start" {
			params["input"] = []any{map[string]any{"type": "text", "text": "continue"}}
		}
		if _, err := router.validateGatewayPolicyParams(appServerRuntimeAgyID, method, params); err != nil {
			t.Fatalf("%s with mimiPreserveThreadPermissions should be allowed for agy: %v", method, err)
		}
		var sanitized map[string]any
		if method == "thread/resume" {
			sanitized = sanitizedGatewayThreadParams(appServerRuntimeAgyID, method, params)
		} else {
			sanitized = sanitizedGatewayTurnParams(appServerRuntimeAgyID, params, dir)
		}
		for _, forbidden := range []string{"approvalPolicy", "approvalsReviewer", "sandbox", "sandboxPolicy", gatewayPreserveThreadPermissionsParam} {
			if _, exists := sanitized[forbidden]; exists {
				t.Fatalf("%s preserve mode must omit %s, got %+v", method, forbidden, sanitized)
			}
		}
	}

	// 与显式权限覆盖同时发送时仍必须拒绝；thread/fork 对 agy 仍不允许。
	if _, err := router.validateGatewayPolicyParams(appServerRuntimeAgyID, "turn/start", map[string]any{
		"threadId":                            "thr-agy-1",
		"cwd":                                 dir,
		"input":                               []any{map[string]any{"type": "text", "text": "conflict"}},
		gatewayPreserveThreadPermissionsParam: true,
		"approvalPolicy":                      "on-request",
	}); err == nil {
		t.Fatalf("expected conflict error when mimiPreserveThreadPermissions is combined with approvalPolicy")
	}
	if _, err := router.validateGatewayPolicyParams(appServerRuntimeAgyID, "thread/fork", map[string]any{
		"threadId":                            "thr-agy-1",
		"cwd":                                 dir,
		gatewayPreserveThreadPermissionsParam: true,
	}); err == nil {
		t.Fatalf("expected agy thread/fork with mimiPreserveThreadPermissions to be rejected")
	}
}
