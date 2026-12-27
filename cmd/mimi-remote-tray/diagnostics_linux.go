//go:build linux

package main

import (
	"errors"
	"strings"
)

// 与共享的错误目录使用相同的 code 和 step。只从已校验的字段选择本地文案，
// 不把 agentd 的原始 message、stderr 或未经验证的修复建议放入菜单。
var linuxEnglishSteps = map[string]string{
	"config_store":       "Configuration",
	"workspace_root":     "Workspace",
	"service_daemon":     "Background service",
	"assistant_codex":    "Codex",
	"assistant_claude":   "Claude Code",
	"assistant_agy":      "Antigravity",
	"assistant_deepseek": "DeepSeek",
	"assistant_any":      "Assistants",
	"network_tailscale":  "Tailscale",
	"network_tailcat":    "Tailcat",
	"network_lan":        "Local network",
	"network_any":        "Phone connection",
}

var linuxEnglishMessages = map[string]string{
	"codex_not_found":              "Install Codex and check again.",
	"codex_version_too_old":        "Update Codex and check again.",
	"codex_signed_out":             "Sign in to Codex and check again.",
	"codex_upstream_unavailable":   "Could not reach Codex. Check the service and try again.",
	"codex_transport_invalid":      "Check or clear the selected Codex connection.",
	"claude_not_found":             "Install Claude Code and check again.",
	"claude_version_too_old":       "Update Claude Code and check again.",
	"claude_signed_out":            "Sign in to Claude Code and check again.",
	"claude_bridge_missing":        "Claude Code bridge unavailable. Reinstall the desktop app.",
	"agy_not_found":                "Install Antigravity and check again.",
	"agy_version_too_old":          "Update Antigravity and check again.",
	"agy_signed_out":               "Sign in to Antigravity and check again.",
	"agy_adapter_missing":          "Antigravity adapter unavailable. Reinstall the desktop app.",
	"runtime_path_invalid":         "{title} — Choose a valid executable or restore automatic detection.",
	"runtime_incompatible":         "{title} — Install a supported version.",
	"runtime_probe_failed":         "{title} — Could not check the assistant. Try again.",
	"runtime_unsupported_platform": "{title} — Unsupported on this platform. You can skip this assistant.",
	"assistant_disabled":           "{title} — This assistant is available. Enable it when needed.",
	"deepseek_not_running":         "Start DeepSeek Harness and check again.",
	"deepseek_auth_failed":         "DeepSeek Harness could not authenticate. Reconnect and try again.",
	"deepseek_no_models":           "Add a model to DeepSeek Harness and check again.",
	"no_enabled_assistant":         "Enable at least one available assistant and pair again.",

	"workspace_confirmation_required":  "On the host, confirm which folder to share with your phone.",
	"workspace_not_found":              "Workspace folder not found. Choose another folder.",
	"workspace_not_directory":          "The selected path is a file. Choose a folder.",
	"workspace_unreadable":             "Choose a workspace folder that the service can read.",
	"config_missing":                   "Choose a workspace folder and save the configuration first.",
	"config_dir_unwritable":            "Cannot write to the configuration folder. Check permissions and free space.",
	"config_permissions_unsafe":        "The configuration file permissions are too broad. Restrict access on the host.",
	"config_invalid":                   "Cannot safely read the configuration. Check the saved files and recovery location.",
	"config_requires_newer_version":    "This configuration needs a newer desktop app. Update and try again.",
	"config_concurrent_change":         "The configuration changed elsewhere. Reload and confirm your choices.",
	"config_commit_failed":             "Could not save changes. The previous configuration is intact. Try again.",
	"config_recovery_required":         "The configuration needs recovery. Check the preserved files on the host.",
	"token_rotation_requires_approval": "This changes the host’s pairing identity. Review the saved configuration first.",
	"legacy_codex_residue":             "Legacy Codex settings found. Review the migration instructions on the host.",

	"tailscale_not_installed":    "Install Tailscale to use this connection.",
	"tailscale_not_connected":    "Connect to Tailscale and check again.",
	"tailscale_disabled":         "Tailscale is connected. Enable it in pairing settings.",
	"tailcat_disabled":           "Tailcat is available. Enable it in pairing settings.",
	"tailcat_unavailable":        "Tailcat is unavailable. Reinstall the desktop app.",
	"tailcat_relay_unreachable":  "Cannot reach the relay. Try again later.",
	"tailcat_busy":               "Tailcat is busy. Try again shortly.",
	"tailcat_settings_invalid":   "Relay settings are invalid or still pending. Check connection settings.",
	"lan_unavailable":            "No trusted LAN found. Connect to a private network and check again.",
	"lan_disabled":               "A local network is available. Enable LAN in pairing settings.",
	"no_direct_network":          "No direct connection available. You can enable Tailcat when pairing.",
	"no_network_available":       "No connection available. Check the network and try again.",
	"network_selection_required": "Choose a connection for pairing.",

	"service_start_timeout":             "Timed out waiting for the service. Check the status again.",
	"service_port_in_use":               "Another app is using the service port. Free the port and try again.",
	"service_version_mismatch":          "The app and service versions differ. Reload the service on the host.",
	"service_not_registered":            "Register and start the service on the host.",
	"service_install_incomplete":        "Service components are missing. Reinstall the desktop app.",
	"service_not_running":               "Start the background service on the host.",
	"service_start_failed":              "The service could not start. Check its status and try again.",
	"pair_host_unreachable":             "Could not reach the host service. Check the connection and try again.",
	"pair_token_mismatch":               "Host identity mismatch. Check service ownership and reload the configuration. Keep the saved host on your phone.",
	"pair_ticket_expired":               "Pairing code expired. Create a new code and scan again. Existing pairings still work.",
	"pair_ticket_invalid":               "Invalid pairing link. Create a new code and scan again.",
	"pair_clock_skew":                   "The device clocks differ. Check the date and time on both devices and pair again.",
	"pair_local_forbidden":              "Scan the code on the host with your phone to pair.",
	"pair_managed_entitlement_required": "Mimi Relay requires an active subscription. Check relay settings.",
	"pair_managed_grant_conflict":       "Mimi Relay access is inactive or expired. Create a new pairing link.",
	"invalid_request":                   "{title} — Check the input and try again.",
	"probe_timeout":                     "{title} — The check timed out. Try again.",
	"internal_error":                    "{title} — Could not complete the action. Try again.",
	"command_timeout":                   "{title} — The command timed out. Check the current step again.",
	"embedded_binary_missing":           "Service executable missing. Reinstall the desktop app.",
}

const linuxEnglishFallback = "Could not complete the action. Run diagnostics or check the host logs and try again."

func englishLinuxDiagnostic(d onboardingResolvedDiagnostic) string {
	if !d.Trusted {
		return linuxEnglishFallback
	}
	if d.LegacyHost {
		return "This host does not support the new setup checks. Update the desktop app and try again."
	}
	message, ok := linuxEnglishMessages[d.Code]
	if !ok {
		return linuxEnglishFallback
	}
	title := fallbackText(linuxEnglishSteps[d.Step], "Background service")
	return strings.ReplaceAll(message, "{title}", title)
}

func formatLinuxTrayError(err error) string {
	if !linuxEnglish() {
		return formatTrayUserError(err)
	}
	var cliErr *onboardingCLIError
	if !errors.As(err, &cliErr) {
		if message := formatTrayUserError(err); message != onboardingSafeFallbackCopy {
			return message
		}
		return linuxEnglishFallback
	}
	d := cliErr.Diagnostic
	message := englishLinuxDiagnostic(d)
	if d.Trusted && d.AllowedFix != nil && d.AllowedFix.Kind == "open_settings" && d.AllowedFix.Target == "host_recovery" {
		if d.ConfigPath != "" {
			message += " Configuration — " + trayDiagnosticPath(d.ConfigPath)
		}
		if d.RecoveryPath != "" {
			message += " Backup — " + trayDiagnosticPath(d.RecoveryPath)
		}
	}
	return message
}

// 只本地化共享脱敏器生成的占位符，不改变脱敏规则。
var linuxRedactionLabels = strings.NewReplacer(
	"[已隐藏配对链接]", "[Pairing link hidden]",
	"[已隐藏带凭据地址]", "[Private address hidden]",
	"[已隐藏含参数地址]", "[Address with parameters hidden]",
	"[已隐藏凭据]", "[Credentials hidden]",
	"[已隐藏路径]", "[Path hidden]",
)
