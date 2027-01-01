//go:build windows

package main

import (
	"errors"
	"strings"
	"testing"
	"time"
)

func TestLanMaintenancePresentationForNetworkStates(t *testing.T) {
	confirmed := true
	for _, tc := range []struct {
		name    string
		network *networkStatus
		err     error
		label   string
	}{
		{"disabled", &networkStatus{Mode: "loopback", PolicyChecked: true, PolicyOK: true}, nil, "开启专用局域网访问…"},
		{"disabled with extra unsafe rules", &networkStatus{Mode: "loopback", PolicyChecked: true, UnsafeRuleCount: 1}, nil, "修复专用局域网防火墙…"},
		{"policy violation", &networkStatus{Mode: "lan", AllowLAN: true, PolicyChecked: true}, nil, "修复专用局域网防火墙…"},
		{"healthy", &networkStatus{Mode: "lan", AllowLAN: true, PolicyChecked: true, PolicyOK: true, FirewallValid: true}, nil, ""},
		{"unknown", nil, nil, ""},
		{"not inspected", &networkStatus{Mode: "lan", AllowLAN: true}, nil, ""},
		{"inspection failed", &networkStatus{Mode: "lan", AllowLAN: true, PolicyChecked: true, PolicyInspectionErr: true}, nil, ""},
		{"inspection failed while disabled", &networkStatus{Mode: "loopback", PolicyChecked: true, PolicyInspectionErr: true}, nil, ""},
		{"status read failed", &networkStatus{Mode: "loopback", PolicyChecked: true, PolicyOK: true}, errors.New("status read failed"), ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			status := agentStatus{Version: "1.2.3", WorkspaceConfirmed: &confirmed, NetworkStatus: tc.network}
			if action := resolveLanMaintenanceAction(status, tc.err, false, false, false); string(action) != tc.label {
				t.Fatalf("menu action = %q, want %q", action, tc.label)
			}
			visible := tc.label != ""
			panel := makeControlPanelPresentationWithMaintenance(status, tc.err, false, false, false, false)
			if panel.LanMaintenanceLabel != tc.label || panel.LanMaintenanceVisible != visible || panel.LanMaintenanceEnabled != visible {
				t.Fatalf("panel maintenance action = %q, visible=%v enabled=%v; want %q, visible=%v enabled=%v",
					panel.LanMaintenanceLabel, panel.LanMaintenanceVisible, panel.LanMaintenanceEnabled, tc.label, visible, visible)
			}
		})
	}
}

func TestControlPanelPresentationForReadyService(t *testing.T) {
	status := agentStatus{
		Version:   "1.2.3",
		Endpoint:  "http://127.0.0.1:8787",
		ProcessOK: true,
		ServiceOK: true,
		DoctorOK:  true,
	}
	presentation := makeControlPanelPresentation(status, nil, false, false)
	if presentation.StateTitle != "服务运行正常" || presentation.StateBadge != "运行正常" {
		t.Fatalf("state title = %q", presentation.StateTitle)
	}
	if presentation.StartEnabled || !presentation.RestartEnabled || !presentation.StopEnabled || !presentation.PairEnabled {
		t.Fatalf("unexpected service actions: %#v", presentation)
	}
	if !presentation.RefreshEnabled || !presentation.DoctorEnabled || !presentation.FixEnabled || !presentation.LogsEnabled {
		t.Fatalf("common actions should be enabled: %#v", presentation)
	}
	if presentation.EndpointValue != "127.0.0.1:8787" || presentation.VersionValue != "1.2.3" {
		t.Fatalf("compact details = endpoint %q version %q", presentation.EndpointValue, presentation.VersionValue)
	}
}

func TestControlPanelPresentationSeparatesCodexAndClaudeConnectionStates(t *testing.T) {
	status := agentStatus{
		Version:   "1.2.3",
		ProcessOK: true,
		ServiceOK: true,
		DoctorOK:  true,
		RuntimeStatus: &runtimeStatus{Runtimes: []runtimeEntry{
			{ID: "codex", Enabled: true, State: "connected"},
			{ID: "claude", Enabled: false, State: "disabled"},
		}},
	}
	presentation := makeControlPanelPresentation(status, nil, false, false)
	if presentation.CodexValue != "已连接" {
		t.Fatalf("Codex state = %q, want 已连接", presentation.CodexValue)
	}
	if presentation.ClaudeValue != "未配置" {
		t.Fatalf("Claude Code state = %q, want 未配置", presentation.ClaudeValue)
	}
	if presentation.AgyValue != "未配置" || presentation.DeepSeekValue != "未配置" {
		t.Fatalf("omitted optional assistants: Antigravity=%q DeepSeek=%q", presentation.AgyValue, presentation.DeepSeekValue)
	}
	if presentation.CodexColor == presentation.ClaudeColor {
		t.Fatal("connected and unconfigured runtimes should use different colors")
	}
}

func TestControlPanelRuntimePresentationSupportsRuntimeStates(t *testing.T) {
	tests := []struct {
		name     string
		snapshot *runtimeStatus
		want     string
	}{
		{name: "available", snapshot: &runtimeStatus{Runtimes: []runtimeEntry{{ID: "codex", Enabled: true, State: "available"}}}, want: "运行时可用"},
		{name: "signed out", snapshot: &runtimeStatus{Runtimes: []runtimeEntry{{ID: "codex", Enabled: true, State: "signed_out"}}}, want: "未登录"},
		{name: "unavailable", snapshot: &runtimeStatus{Runtimes: []runtimeEntry{{ID: "codex", Enabled: true, State: "unavailable"}}}, want: "不可用"},
		{name: "refreshing", snapshot: &runtimeStatus{Refreshing: true, Runtimes: []runtimeEntry{{ID: "codex", Enabled: true, State: "unavailable", Reason: "refresh_in_progress"}}}, want: "正在检查"},
		{name: "stale", snapshot: &runtimeStatus{Stale: true, Runtimes: []runtimeEntry{{ID: "codex", Enabled: true, State: "connected"}}}, want: "状态已过期"},
		{name: "stale refreshing", snapshot: &runtimeStatus{Stale: true, Refreshing: true, Runtimes: []runtimeEntry{{ID: "codex", Enabled: true, State: "connected"}}}, want: "正在刷新"},
		{name: "stale disabled refreshing", snapshot: &runtimeStatus{Stale: true, Refreshing: true, Runtimes: []runtimeEntry{{ID: "codex", Enabled: false, State: "disabled"}}}, want: "正在刷新"},
		{name: "missing runtime", snapshot: &runtimeStatus{}, want: "状态未知"},
	}
	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			got := makeControlPanelRuntimePresentation(testCase.snapshot, "codex", true)
			if got.Value != testCase.want {
				t.Fatalf("runtime state = %q, want %q", got.Value, testCase.want)
			}
		})
	}
}

func TestControlPanelRuntimeStatusDoesNotDependOnCodexReadiness(t *testing.T) {
	status := agentStatus{
		Version:   "1.2.3",
		ProcessOK: true,
		ServiceOK: false,
		RuntimeStatus: &runtimeStatus{Runtimes: []runtimeEntry{
			{ID: "codex", Enabled: true, State: "unavailable"},
			{ID: "claude", Enabled: true, State: "connected"},
		}},
	}
	presentation := makeControlPanelPresentation(status, nil, false, false)
	if presentation.CodexValue != "不可用" {
		t.Fatalf("Codex state = %q, want 不可用", presentation.CodexValue)
	}
	if presentation.ClaudeValue != "已连接" {
		t.Fatalf("Claude state = %q, want 已连接", presentation.ClaudeValue)
	}
}

func TestControlPanelPresentationForStoppedService(t *testing.T) {
	status := agentStatus{Version: "1.2.3"}
	presentation := makeControlPanelPresentation(status, nil, false, false)
	if presentation.StateTitle != "服务已停止" {
		t.Fatalf("state title = %q", presentation.StateTitle)
	}
	if !presentation.StartEnabled || presentation.RestartEnabled || presentation.StopEnabled || presentation.PairEnabled {
		t.Fatalf("unexpected stopped actions: %#v", presentation)
	}
	if !strings.Contains(presentation.StateSummary, "启动服务") {
		t.Fatalf("stopped summary is not actionable: %s", presentation.StateSummary)
	}
}

func TestControlPanelPresentationExplainsUnsafeNetworkPolicy(t *testing.T) {
	status := agentStatus{
		Version:   "1.2.3",
		ProcessOK: true,
		ServiceOK: true,
		DoctorOK:  true,
		NetworkStatus: &networkStatus{
			PolicyChecked: true,
			PolicyOK:      false,
		},
	}
	presentation := makeControlPanelPresentation(status, nil, false, false)
	if presentation.StateTitle != "服务需要处理" {
		t.Fatalf("state title = %q", presentation.StateTitle)
	}
	if !strings.Contains(presentation.StateSummary, "配置或依赖需要处理") {
		t.Fatalf("warning summary overstates readiness: %s", presentation.StateSummary)
	}
}

func TestControlPanelPresentationDisablesConflictingActionsWhileBusy(t *testing.T) {
	status := agentStatus{
		Version:   "1.2.3",
		ProcessOK: true,
		ServiceOK: true,
		DoctorOK:  true,
	}
	presentation := makeControlPanelPresentation(status, nil, true, false)
	if presentation.RefreshEnabled || presentation.StartEnabled || presentation.RestartEnabled ||
		presentation.StopEnabled || presentation.PairEnabled || presentation.DoctorEnabled ||
		presentation.FixEnabled || presentation.LogsEnabled {
		t.Fatalf("busy panel exposed an action: %#v", presentation)
	}
	if !strings.Contains(presentation.StateSummary, "请稍候") {
		t.Fatalf("busy summary missing progress feedback: %s", presentation.StateSummary)
	}
}

func TestControlPanelPresentationHandlesPairingAndStatusErrors(t *testing.T) {
	status := agentStatus{
		Version:   "1.2.3",
		ProcessOK: true,
		ServiceOK: true,
		DoctorOK:  true,
	}
	if makeControlPanelPresentation(status, nil, false, true).PairEnabled {
		t.Fatal("pairing action should be disabled while a pairing terminal is already open")
	}

	presentation := makeControlPanelPresentation(agentStatus{}, errors.New("first line\r\n second line"), false, false)
	if presentation.StateTitle != "无法读取服务状态" || presentation.StateBadge != "不可用" {
		t.Fatalf("state title = %q", presentation.StateTitle)
	}
	if strings.Contains(presentation.StateSummary, "\r") || strings.Contains(presentation.StateSummary, "\n") {
		t.Fatalf("error summary should remain one line: %q", presentation.StateSummary)
	}
	if !strings.Contains(presentation.StateSummary, "first line second line") {
		t.Fatalf("error summary lost useful context: %q", presentation.StateSummary)
	}
}

func TestControlPanelPresentationKeepsLastGoodStatusAfterRefreshError(t *testing.T) {
	status := agentStatus{Version: "1.2.3", ProcessOK: true, ServiceOK: true, DoctorOK: true}
	presentation := makeControlPanelPresentation(status, errors.New("refresh timed out"), false, false)
	if presentation.StateTitle != "服务运行正常" || presentation.StartEnabled || !presentation.StopEnabled {
		t.Fatalf("refresh error replaced the last good service state: %#v", presentation)
	}
	if !strings.Contains(presentation.StateSummary, "当前显示上次状态") {
		t.Fatalf("refresh warning is missing: %q", presentation.StateSummary)
	}
}

func TestCompactControlPanelNetworkUsesShortWindowsLabels(t *testing.T) {
	status := &networkStatus{
		Mode:            "lan",
		NetworkCategory: "Private",
		PolicyChecked:   true,
		PolicyOK:        false,
	}
	if got := compactControlPanelNetwork(status); got != "局域网 · 专用 · 需处理" {
		t.Fatalf("compact network = %q", got)
	}
}

func TestMakePairingMatrixBuildsDrawableQRCode(t *testing.T) {
	matrix, err := makePairingMatrix("mimiremote://pair?endpoint=http%3A%2F%2F127.0.0.1%3A8787&pair_sig=short-ticket")
	if err != nil {
		t.Fatalf("make pairing matrix: %v", err)
	}
	if len(matrix) < 21 || len(matrix) != len(matrix[0]) {
		t.Fatalf("unexpected QR matrix size: %dx%d", len(matrix), len(matrix[0]))
	}
	dark := 0
	for _, row := range matrix {
		for _, value := range row {
			if value {
				dark++
			}
		}
	}
	if dark == 0 {
		t.Fatal("QR matrix contains no dark modules")
	}
}

func TestFormatPairingExpiryExplainsShortLifetime(t *testing.T) {
	now := time.Date(2026, 8, 9, 17, 55, 30, 0, time.FixedZone("CST", 8*3600))
	formatted := formatPairingExpiryAt("2026-08-09T18:00:00+08:00", now)
	if !strings.Contains(formatted, "剩余 4 分 30 秒") || strings.Contains(formatted, "10 分钟") {
		t.Fatalf("pairing expiry = %q", formatted)
	}
	if expired := formatPairingExpiryAt("2026-08-09T17:55:00+08:00", now); expired != "已过期" {
		t.Fatalf("expired pairing expiry = %q, want 已过期", expired)
	}
}

func TestControlPanelPresentationShowsAllFourAssistantsAndFirstSetupGate(t *testing.T) {
	pending := false
	confirmed := true
	status := agentStatus{
		Version:            "1.2.3",
		ProcessOK:          true,
		ServiceOK:          true,
		DoctorOK:           true,
		WorkspaceConfirmed: &pending,
		RuntimeStatus: &runtimeStatus{Runtimes: []runtimeEntry{
			{ID: "codex", Enabled: true, State: "ready"},
			{ID: "claude", Enabled: true, State: "signed_out"},
			{ID: "agy", Enabled: true, State: "unsupported_platform"},
			{ID: "deepseek", Enabled: true, State: "available"},
		}},
	}
	pPending := makeControlPanelPresentation(status, nil, false, false)
	if pPending.CodexValue != "已连接" || pPending.ClaudeValue != "未登录" ||
		pPending.AgyValue != "此平台不支持" || pPending.DeepSeekValue != "运行时可用" {
		t.Fatalf("four assistants presentation = %+v", pPending)
	}
	if !pPending.FirstSetupVisible || !pPending.FirstSetupEnabled || pPending.PairEnabled {
		t.Fatalf("pending workspace must show 完成首次设置… and disable pairing: %+v", pPending)
	}

	recovery := makeControlPanelPresentation(status, errors.New("configuration requires recovery"), false, false)
	if recovery.FirstSetupEnabled || recovery.PairEnabled {
		t.Fatal("failed configuration refresh allowed setup or pairing from cached status")
	}

	status.WorkspaceConfirmed = &confirmed
	pConfirmed := makeControlPanelPresentation(status, nil, false, false)
	if pConfirmed.FirstSetupVisible || pConfirmed.FirstSetupEnabled || !pConfirmed.PairEnabled {
		t.Fatalf("confirmed workspace must hide 完成首次设置… and allow pairing: %+v", pConfirmed)
	}

	status.WorkspaceConfirmed = nil
	pLegacy := makeControlPanelPresentation(status, nil, false, false)
	if pLegacy.FirstSetupVisible || !pLegacy.PairEnabled {
		t.Fatalf("omitted workspace_confirmed on valid legacy status must stay confirmed: %+v", pLegacy)
	}

	if panelActionLabel(panelPair) != "配对设备…" ||
		panelActionLabel(panelPairCopy) != "复制配对链接" ||
		panelActionLabel(panelFirstSetup) != "完成首次设置…" {
		t.Fatal("unified Windows control panel action labels drifted")
	}
}

func TestControlPanelTypedErrorAndPairingVaultFakeClipboard(t *testing.T) {
	typedErr := &onboardingCLIError{
		Diagnostic: onboardingResolvedDiagnostic{
			Code:    "no_enabled_assistant",
			Step:    "assistant_any",
			Message: "尚未启用任何可用的 AI 助手，请至少启用一个助手后重试。",
			Trusted: true,
		},
	}
	summary := compactControlPanelError(typedErr)
	if !strings.Contains(summary, "尚未启用任何可用的 AI 助手") {
		t.Fatalf("typed error lost localized message: %q", summary)
	}

	now := time.Date(2026, 11, 26, 12, 0, 0, 0, time.UTC)
	var copied []string
	panel := &controlPanel{
		pairingView:    true,
		pairingNetwork: "tailscale",
		pairingVault:   pairingLinkVault{now: func() time.Time { return now }},
		clipboardCopy: func(_ uintptr, value string) error {
			copied = append(copied, value)
			return nil
		},
	}
	if err := panel.copyActivePairingLink(); err == nil || len(copied) != 0 {
		t.Fatal("copy succeeded before pairing ticket was issued")
	}

	url1 := "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.1%3A8787&pair_sig=win-ticket-1"
	gen := panel.pairingVault.Begin("tailscale")
	panel.pairingGen = gen
	if !panel.pairingVault.Store(gen, "tailscale", url1, now.Add(2*time.Minute)) {
		t.Fatal("failed to store Windows pairing link")
	}
	panel.pairingInfo = pairingInfo{Endpoint: "http://100.64.0.1:8787", PairExpiresAt: now.Add(2 * time.Minute).Format(time.RFC3339)}
	if err := panel.copyActivePairingLink(); err != nil || len(copied) != 1 || copied[0] != url1 {
		t.Fatalf("fake clipboard got %v, err=%v", copied, err)
	}

	// Expiry tick wipes the link so it is no longer copyable.
	now = now.Add(3 * time.Minute)
	panel.handlePairingTick()
	if err := panel.copyActivePairingLink(); err == nil || len(copied) != 1 {
		t.Fatalf("expired link remained copyable: err=%v copied=%v", err, copied)
	}

	// Leaving pairing view clears the link.
	gen2 := panel.pairingVault.Begin("tailscale")
	panel.pairingVault.Store(gen2, "tailscale", url1, now.Add(2*time.Minute))
	panel.showDashboardView()
	if err := panel.copyActivePairingLink(); err == nil || len(copied) != 1 {
		t.Fatalf("link remained copyable after leaving pairing view: err=%v copied=%v", err, copied)
	}
}

func TestControlPanelScalesLayoutFor4KDisplayDPI(t *testing.T) {
	panel := controlPanel{dpi: 192}
	if got := panel.scale(600); got != 1200 {
		t.Fatalf("600 logical pixels at 200%% DPI = %d, want 1200", got)
	}
	rect := panel.scaledRect(16, 76, 568, 326)
	if rect.Left != 32 || rect.Top != 152 || rect.Right != 1136 || rect.Bottom != 652 {
		t.Fatalf("scaled card rect = %#v", rect)
	}
	panel.dpi = 144
	if got := panel.scale(34); got != 51 {
		t.Fatalf("34 logical pixels at 150%% DPI = %d, want 51", got)
	}
	if width, height := scaleControlPanelValue(controlPanelLogicalWidth, 144), scaleControlPanelValue(controlPanelLogicalHeight, 144); width != 900 || height != 945 {
		t.Fatalf("control panel bounds at 150%% DPI = %dx%d, want 900x945", width, height)
	}
	if width, height := scaleControlPanelValue(controlPanelLogicalWidth, 192), scaleControlPanelValue(controlPanelLogicalHeight, 192); width != 1200 || height != 1260 {
		t.Fatalf("control panel bounds at 200%% DPI = %dx%d, want 1200x1260", width, height)
	}
}

func TestControlPanelPresentationIdentityRejectionOverridesPriorStatusError(t *testing.T) {
	priorErr := errors.New("refresh timed out")
	for _, tc := range []struct {
		name      string
		processOK bool
	}{
		{name: "stopped cached status with prior error", processOK: false},
		{name: "running cached status with prior error", processOK: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			confirmed := true
			status := agentStatus{
				Version:            "1.2.3",
				ProcessOK:          tc.processOK,
				ServiceOK:          tc.processOK,
				WorkspaceConfirmed: &confirmed,
			}
			presentation := makeControlPanelPresentationWithMaintenance(status, priorErr, false, true, false, false)
			if presentation.RefreshEnabled || presentation.StartEnabled || presentation.RestartEnabled ||
				presentation.StopEnabled || presentation.PairEnabled || presentation.DoctorEnabled ||
				presentation.FixEnabled || presentation.LanMaintenanceVisible || presentation.LanMaintenanceEnabled {
				t.Fatalf("identity rejection with prior status error left executable action enabled: %+v", presentation)
			}
			if !presentation.FirstSetupVisible || !presentation.FirstSetupEnabled || !presentation.LogsEnabled {
				t.Fatalf("identity-rejected panel must keep download recovery and local logs actionable: %+v", presentation)
			}
			if presentation.StateTitle != "维护身份校验失败" || presentation.StateBadge != "需重新安装" {
				t.Fatalf("prior status error masked maintenance identity rejection: title=%q badge=%q summary=%q",
					presentation.StateTitle, presentation.StateBadge, presentation.StateSummary)
			}
		})
	}
}
