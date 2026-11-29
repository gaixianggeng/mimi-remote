//go:build windows

package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
)

func (a *trayApplication) newMaintenanceRunner() maintenanceRunner {
	if a.maintenanceOverride != nil {
		return *a.maintenanceOverride
	}
	return maintenanceRunner{
		installDir:      a.maintenanceInstallDirectory(),
		expectedVersion: releaseVersion,
		publisherSHA256: releasePublisherSHA256,
		ops:             defaultWindowsMaintenanceOps(),
	}
}

func (a *trayApplication) maintenanceInstallDirectory() string {
	if a.controller != nil && a.controller.agentPath != "" {
		return filepath.Dir(a.controller.agentPath)
	}
	if executable, err := os.Executable(); err == nil {
		return filepath.Dir(executable)
	}
	return ""
}

func (a *trayApplication) rejectionLatch() *maintenanceRejectionLatch {
	if a == nil {
		return nil
	}
	if a.controller != nil {
		return &a.controller.rejectionLatch
	}
	return &a.fallbackRejectionLatch
}

func (a *trayApplication) isMaintenanceIdentityRejected() bool {
	return a.rejectionLatch().IsRejected()
}

func (a *trayApplication) dialogFunc() func(uintptr, string, string, uint32) int {
	if a != nil && a.showDialogFn != nil {
		return a.showDialogFn
	}
	return showMessage
}

func (a *trayApplication) openURLFunc() func(string) error {
	if a != nil && a.openURLFn != nil {
		return a.openURLFn
	}
	return shellOpenPath
}

func (a *trayApplication) isBrokerBlocked() bool {
	return a == nil || a.controller == nil || a.isMaintenanceIdentityRejected()
}

func (a *trayApplication) blockIfBrokerUnavailable() bool {
	if a == nil {
		return true
	}
	if a.controller == nil {
		a.promptMissingBrokerRecovery(a.dialogFunc(), a.openURLFunc())
		return true
	}
	if a.isMaintenanceIdentityRejected() {
		a.promptIdentityRejectedRecovery(a.dialogFunc(), a.openURLFunc())
		return true
	}
	return false
}

func (a *trayApplication) promptIdentityRejectedRecovery(
	show func(uintptr, string, string, uint32) int,
	openURL func(string) error,
) {
	if show == nil {
		return
	}
	maintErr := newMaintenanceError(maintenanceFailureIdentityMismatch)
	body := maintErr.Message + "\r\n\r\n是否立即打开官方下载页面？"
	if show(a.window, "Mimi Remote 恢复", body, mbYesNo|mbIconWarning) == idYes && openURL != nil {
		_ = openURL(maintenanceOfficialDownloadURL)
	}
}

func statusHasLANEnabled(status agentStatus) bool {
	return (status.ModuleStatus != nil && status.ModuleStatus.LANEnabled) ||
		(status.NetworkStatus != nil && status.NetworkStatus.AllowLAN)
}

type lanMaintenanceAction string

const (
	lanMaintenanceNone   lanMaintenanceAction = ""
	lanMaintenanceEnable lanMaintenanceAction = "开启专用局域网访问…"
	lanMaintenanceRepair lanMaintenanceAction = "修复专用局域网防火墙…"
)

func resolveLanMaintenanceAction(status agentStatus, statusErr error, preflightPending bool, brokerMissing bool, identityRejected bool) lanMaintenanceAction {
	network := status.NetworkStatus
	// 刷新失败时旧状态仍用于显示，但必须有本次有效的网络策略检查才能启动维护。
	if brokerMissing || identityRejected || statusErr != nil || status.Version == "" ||
		needsFirstSetup(status, statusErr, preflightPending) || network == nil || !network.PolicyChecked || network.PolicyInspectionErr {
		return lanMaintenanceNone
	}
	if network.UnsafeRuleCount > 0 {
		return lanMaintenanceRepair
	}
	if !statusHasLANEnabled(status) {
		switch network.Mode {
		case "loopback", "tailscale", "specific":
			return lanMaintenanceEnable
		}
		return lanMaintenanceNone
	}
	if !isAffirmativeLANPolicyOK(status) {
		return lanMaintenanceRepair
	}
	return lanMaintenanceNone
}

func (a *trayApplication) runFirstSetupMaintenance() {
	if a.controller == nil {
		a.promptMissingBrokerRecovery(showMessage, shellOpenPath)
		return
	}
	if a.isMaintenanceIdentityRejected() {
		a.openOfficialDownloadRecovery()
		return
	}
	if !a.firstSetupRequired() {
		return
	}
	if !a.beginBusy() {
		return
	}
	go func() {
		defer a.endBusy()
		a.executeFirstSetupMaintenance(showMessage, shellOpenPath)
	}()
}

func (a *trayApplication) runLanFirewallMaintenance() {
	if a.controller == nil {
		a.promptMissingBrokerRecovery(showMessage, shellOpenPath)
		return
	}
	if a.isMaintenanceIdentityRejected() {
		a.openOfficialDownloadRecovery()
		return
	}
	if a.firstSetupRequired() {
		return
	}
	if !a.beginBusy() {
		return
	}
	go func() {
		defer a.endBusy()
		a.executeLanFirewallMaintenance(showMessage, shellOpenPath)
	}()
}

func (a *trayApplication) openOfficialDownloadRecovery() {
	a.executeOfficialDownloadRecovery(showMessage, shellOpenPath)
}

func (a *trayApplication) executeOfficialDownloadRecovery(
	show func(uintptr, string, string, uint32) int,
	openURL func(string) error,
) {
	if openURL != nil {
		if err := openURL(maintenanceOfficialDownloadURL); err == nil {
			return
		}
	}
	if show != nil {
		show(a.window, "下载正式安装包", "请前往桌面端正式下载页获取已签名的安装包："+maintenanceOfficialDownloadURL, mbOK|mbIconInfo)
	}
}

func (a *trayApplication) promptMissingBrokerRecovery(
	show func(uintptr, string, string, uint32) int,
	openURL func(string) error,
) {
	if show == nil {
		return
	}
	maintErr := newMaintenanceError(maintenanceFailureImageMissing)
	body := maintErr.Message + "\r\n\r\n是否立即打开官方下载页面？"
	if show(a.window, "Mimi Remote 恢复", body, mbYesNo|mbIconWarning) == idYes && openURL != nil {
		_ = openURL(maintenanceOfficialDownloadURL)
	}
}

func (a *trayApplication) runMaintenance(purpose maintenancePurpose) error {
	startedAt := a.rejectionLatch().rejectionVersion()
	runner := a.newMaintenanceRunner()
	outcome, err := runner.RunModifyForPurpose(context.Background(), purpose)
	accepted := a.applyMaintenanceOutcome(outcome, err, startedAt)
	// 回读被拒收时返回错误，避免调用方显示成功气泡。
	if err == nil && !accepted {
		return newMaintenanceError(maintenanceFailureStatusReadFailed)
	}
	return err
}

func (a *trayApplication) applyMaintenanceOutcome(outcome maintenanceRunOutcome, err error, startedAt uint64) bool {
	latch := a.rejectionLatch()
	a.mu.Lock()
	readbackAccepted := latch.ApplyOutcome(outcome, err, startedAt, a.maintenanceInstallDirectory())
	if readbackAccepted {
		a.controller.applyVerifiedMaintenanceStatus(outcome.Status)
		// 固定回读可在保持拒绝时更新状态，普通状态刷新仍受拒绝限制。
		a.statusRequest++
		a.statusApplied = a.statusRequest
		a.status = outcome.Status
		a.statusErr = nil
		a.preflightSetupPending = false
	}
	a.mu.Unlock()
	if a.window != 0 && (readbackAccepted || latch.IsRejected()) {
		procPostMessageW.Call(a.window, wmTrayRefresh, 0, 0)
	}
	return readbackAccepted
}

func (a *trayApplication) executeFirstSetupMaintenance(
	show func(uintptr, string, string, uint32) int,
	openURL func(string) error,
) {
	if a.isMaintenanceIdentityRejected() {
		a.promptIdentityRejectedRecovery(show, openURL)
		return
	}
	if !a.firstSetupRequired() {
		return
	}

	if err := a.runMaintenance(maintenancePurposeConfirmWorkspace); err != nil {
		var maintErr *maintenanceError
		if errors.As(err, &maintErr) && maintErr.FallbackToDownload {
			body := maintErr.Message + "\r\n\r\n是否立即打开官方下载页面？"
			if show(a.window, "完成首次设置", body, mbYesNo|mbIconWarning) == idYes && openURL != nil {
				_ = openURL(maintenanceOfficialDownloadURL)
			}
			return
		}
		show(a.window, "完成首次设置", formatTrayUserError(err), mbOK|mbIconWarning)
		return
	}

	if a.firstSetupRequired() {
		show(a.window, "完成首次设置", newMaintenanceError(maintenanceFailureStatusStillUnconfirmed).Message, mbOK|mbIconInfo)
		return
	}
	if a.window != 0 {
		a.showBalloon("Mimi Remote", "首次设置已完成，服务状态已刷新。", niifInfo)
	}
}

func (a *trayApplication) executeLanFirewallMaintenance(
	show func(uintptr, string, string, uint32) int,
	openURL func(string) error,
) {
	a.mu.RLock()
	identityRejected := a.isMaintenanceIdentityRejected()
	action := resolveLanMaintenanceAction(a.status, a.statusErr, a.preflightSetupPending, a.controller == nil, identityRejected)
	a.mu.RUnlock()
	if identityRejected {
		a.promptIdentityRejectedRecovery(show, openURL)
		return
	}
	if action == lanMaintenanceNone {
		return
	}

	if err := a.runMaintenance(maintenancePurposeLANFirewall); err != nil {
		var maintErr *maintenanceError
		if errors.As(err, &maintErr) && maintErr.FallbackToDownload {
			body := maintErr.Message + "\r\n\r\n是否立即打开官方下载页面？"
			if show(a.window, "专用局域网防火墙", body, mbYesNo|mbIconWarning) == idYes && openURL != nil {
				_ = openURL(maintenanceOfficialDownloadURL)
			}
			return
		}
		show(a.window, "专用局域网防火墙", formatTrayUserError(err), mbOK|mbIconWarning)
		return
	}

	if a.window != 0 {
		a.showBalloon("Mimi Remote", "专用网络防火墙与局域网访问已生效。", niifInfo)
	}
}
