//go:build linux

package main

import (
	"os"
	"strings"
)

// 托盘和管理终端分别启动，沿用同一套进程环境。语言选择不写入主机配置，
// 也不改变传给 agentd 的 locale，日志、诊断原文和用户输入保持原样。
func linuxEnglish() bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv("MIMI_TRAY_LANG"))) {
	case "zh":
		return false
	case "en":
		return true
	}
	locale := firstNonEmpty(os.Getenv("LC_ALL"), os.Getenv("LC_MESSAGES"), os.Getenv("LANG"))
	if i := strings.IndexAny(locale, "_-.@"); i >= 0 {
		locale = locale[:i]
	}
	return !strings.EqualFold(locale, "zh")
}

func linuxText(zh, en string) string {
	if linuxEnglish() {
		return en
	}
	return zh
}

func linuxAssistantTitle(entry runtimeEntry) string {
	if strings.TrimSpace(entry.Title) == "" && strings.TrimSpace(entry.ID) == "" {
		return linuxText("助手", "Assistant")
	}
	return trayAssistantTitle(entry.ID, entry.Title)
}

func linuxNetworkSummary(n networkStatus) string {
	if !linuxEnglish() {
		return "外部" + n.detailLines()[0]
	}
	mode := map[string]string{
		"loopback":  "Local only",
		"tailscale": "Tailscale",
		"lan":       "LAN",
		"specific":  "Specific address",
	}[strings.ToLower(strings.TrimSpace(n.Mode))]
	parts := []string{fallbackText(mode, "Unknown")}
	if alias := strings.TrimSpace(n.InterfaceAlias); alias != "" {
		parts = append(parts, alias)
	}
	if category := strings.TrimSpace(n.NetworkCategory); category != "" {
		if strings.EqualFold(category, "DomainAuthenticated") {
			category = "Domain"
		}
		parts = append(parts, category)
	}
	return "Network     " + strings.Join(parts, " — ")
}
