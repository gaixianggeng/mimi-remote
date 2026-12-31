//go:build linux

package main

import (
	"fmt"
	"sync"

	"github.com/godbus/dbus/v5"
)

const trayMenuInterface = "com.canonical.dbusmenu"
const trayMenuPath = dbus.ObjectPath("/MenuBar")

type linuxMenuItem struct {
	ID        int32
	Label     string
	Action    string
	Enabled   bool
	Separator bool
	Children  []linuxMenuItem
}

type linuxTraySnapshot struct {
	Status       agentStatus
	HasStatus    bool
	Error        string
	Busy         bool
	Tailcat      linuxTailcatStatus
	HasTailcat   bool
	TailcatError string
	UIError      string
	HasPairLink  bool
}

func (s linuxTraySnapshot) title() string {
	if !s.HasStatus {
		return linuxText("等待服务状态", "Checking service status…")
	}
	if linuxEnglish() {
		return s.Status.lifecycleLabel("Running", "Service needs attention", "Service stopped")
	}
	return s.Status.lifecycleTitle()
}

func linuxMenuItems(s linuxTraySnapshot) []linuxMenuItem {
	items := []linuxMenuItem{{ID: 1, Label: linuxText("Mimi Remote · ", "Mimi Remote — ") + s.title()}}
	if s.Busy {
		items = append(items, linuxMenuItem{ID: 2, Label: linuxText("正在处理…", "Working…")})
	}
	if s.Error != "" {
		items = append(items, linuxMenuItem{ID: 3, Label: linuxText("刷新失败 · ", "Refresh failed — ") + fallbackText(s.Error, linuxText("稍后重试", "Try again shortly"))})
	}
	if s.UIError != "" {
		items = append(items, linuxMenuItem{ID: 9, Label: s.UIError})
	}
	if s.HasStatus {
		if s.Status.RuntimeStatus != nil {
			for i, runtime := range s.Status.RuntimeStatus.Runtimes {
				if !runtime.Enabled {
					continue
				}
				items = append(items, linuxMenuItem{ID: int32(20 + i), Label: fmt.Sprintf(linuxText("%s · %s", "%s — %s"), linuxAssistantTitle(runtime), linuxRuntimeLabel(runtime.State))})
			}
			if s.Status.RuntimeStatus.Stale || s.Status.RuntimeStatus.Refreshing {
				items = append(items, linuxMenuItem{ID: 7, Label: linuxText("Runtime 状态正在刷新或已过期", "Assistant status may be out of date")})
			}
		}
		items = append(items, linuxMenuItem{ID: 8, Label: linuxText("Tailcat · ", "Tailcat — ") + s.tailcatTitle()})
	}
	available := !s.Busy
	fresh := available && s.HasStatus && s.Error == ""
	items = append(items,
		linuxMenuItem{ID: 90, Separator: true},
		linuxMenuItem{ID: 100, Label: linuxText("在终端中打开", "Open management window"), Action: "status", Enabled: true},
		linuxMenuItem{ID: 101, Label: linuxText("刷新状态", "Refresh status"), Action: "refresh", Enabled: available},
	)
	items = append(items,
		linuxMenuItem{ID: 120, Label: linuxText("生成并复制配对链接", "Create and copy pairing link"), Enabled: fresh && s.Status.ServiceOK, Children: []linuxMenuItem{
			{ID: 410, Label: "Tailscale", Action: "pair-tailscale", Enabled: fresh && s.Status.ServiceOK},
			{ID: 402, Label: linuxText("内置连接（Tailcat）", "Built-in connection (Tailcat)"), Action: "pair-tailcat", Enabled: fresh && s.Status.ServiceOK},
			{ID: 411, Label: linuxText("同一局域网", "Same local network (LAN)"), Action: "pair-lan", Enabled: fresh && s.Status.ServiceOK && s.Status.NetworkStatus != nil && s.Status.NetworkStatus.AllowLAN},
		}},
		linuxMenuItem{ID: 119, Label: linuxText("复制当前配对链接", "Copy current pairing link"), Action: "copy-pair-link", Enabled: available && s.HasPairLink},
		linuxMenuItem{ID: 103, Label: linuxText("复制连接地址", "Copy connection address"), Action: "copy-endpoint", Enabled: s.HasStatus && s.Status.Endpoint != ""},
		linuxMenuItem{ID: 91, Separator: true},
		linuxMenuItem{ID: 112, Label: linuxText("服务管理", "Manage service"), Enabled: true, Children: []linuxMenuItem{
			{ID: 106, Label: linuxText("启动服务…", "Start service…"), Action: "start", Enabled: fresh && !s.Status.ProcessOK},
			{ID: 107, Label: linuxText("重启服务…", "Restart service…"), Action: "restart", Enabled: fresh && s.Status.ProcessOK},
			{ID: 108, Label: linuxText("停止服务…", "Stop service…"), Action: "stop", Enabled: fresh && s.Status.ProcessOK},
			{ID: 114, Separator: true},
			{ID: 115, Label: linuxText("启用 Tailcat…", "Enable Tailcat…"), Action: "tailcat-enable", Enabled: fresh && s.Status.ServiceOK && s.HasTailcat && s.TailcatError == "" && !s.Tailcat.Enabled},
			{ID: 116, Label: linuxText("关闭 Tailcat…", "Disable Tailcat…"), Action: "tailcat-disable", Enabled: fresh && s.Status.ServiceOK && s.HasTailcat && s.TailcatError == "" && s.Tailcat.Enabled},
			{ID: 117, Label: linuxText("改用 Mimi 中转…", "Switch to Mimi Relay…"), Action: "tailcat-enter-managed", Enabled: fresh && s.Status.ServiceOK && s.HasTailcat && s.TailcatError == "" && s.Tailcat.Mode != "managed"},
			{ID: 118, Label: linuxText("停用 Mimi 中转…", "Disable Mimi Relay…"), Action: "tailcat-exit-managed", Enabled: fresh && s.Status.ServiceOK && s.HasTailcat && s.TailcatError == "" && s.Tailcat.Mode == "managed"},
		}},
		linuxMenuItem{ID: 113, Label: linuxText("诊断与日志", "Diagnostics and logs"), Enabled: true, Children: []linuxMenuItem{
			{ID: 104, Label: linuxText("运行诊断…", "Run diagnostics…"), Action: "doctor", Enabled: available},
			{ID: 105, Label: linuxText("查看日志…", "View logs…"), Action: "logs", Enabled: available},
		}},
		linuxMenuItem{ID: 92, Separator: true},
		linuxMenuItem{ID: 109, Label: linuxText("退出托盘", "Quit tray"), Action: "quit", Enabled: true},
	)
	redactLinuxMenuItems(items)
	return items
}

func redactLinuxMenuItems(items []linuxMenuItem) {
	for i := range items {
		items[i].Label = truncateUTF16Text(redactTrayText(items[i].Label), 150)
		if len(items[i].Children) > 0 {
			redactLinuxMenuItems(items[i].Children)
		}
	}
}

func (s linuxTraySnapshot) tailcatTitle() string {
	if s.TailcatError != "" || !s.HasTailcat {
		return linuxText("状态暂不可用", "Status unavailable")
	}
	if !s.Tailcat.Enabled {
		return linuxText("未启用", "Disabled")
	}
	if !s.Tailcat.Running {
		return linuxText("需要处理", "Needs attention")
	}
	if s.Tailcat.Mode == "managed" {
		return fmt.Sprintf(linuxText("运行中 · Mimi 中转 · %d 台已配对", "Running — Mimi Relay — %d paired"), s.Tailcat.PairedDeviceCount)
	}
	return fmt.Sprintf(linuxText("运行中 · %d 台已配对", "Running — %d paired"), s.Tailcat.PairedDeviceCount)
}

func linuxRuntimeLabel(state string) string {
	switch state {
	case "connected", "ready":
		return linuxText("已连接", "Connected")
	case "available":
		return linuxText("运行时可用", "Available")
	case "signed_out":
		return linuxText("未登录", "Signed out")
	case "unavailable":
		return linuxText("不可用", "Unavailable")
	case "disconnected":
		return linuxText("未连接", "Disconnected")
	case "connecting":
		return linuxText("连接中", "Connecting…")
	case "disabled":
		return linuxText("未启用", "Disabled")
	case "unsupported", "unsupported_platform":
		return linuxText("此平台不支持", "Unsupported on this platform")
	}
	return linuxText("状态未知", "Unknown")
}

func flattenLinuxMenu(items []linuxMenuItem) []linuxMenuItem {
	var result []linuxMenuItem
	for _, item := range items {
		result = append(result, item)
		result = append(result, flattenLinuxMenu(item.Children)...)
	}
	return result
}

// DBusMenu has the wire layout (ia{sv}av); children must be variants, not
// recursive structs, so clients such as Waybar and Plasma can deserialize it.
type linuxMenuLayout struct {
	ID         int32
	Properties map[string]dbus.Variant
	Children   []dbus.Variant
}
type linuxMenuProperties struct {
	ID         int32
	Properties map[string]dbus.Variant
}
type linuxMenuEvent struct {
	ID        int32
	EventID   string
	Data      dbus.Variant
	Timestamp uint32
}
type linuxDBusMenu struct {
	mu       sync.RWMutex
	items    []linuxMenuItem
	revision uint32
	dispatch func(string)
}

func (m *linuxDBusMenu) update(items []linuxMenuItem) uint32 {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.items = items
	m.revision++
	return m.revision
}
func menuProperties(item linuxMenuItem, names []string) map[string]dbus.Variant {
	all := map[string]dbus.Variant{"label": dbus.MakeVariant(item.Label), "enabled": dbus.MakeVariant(item.Enabled), "visible": dbus.MakeVariant(true)}
	if item.Separator {
		all["type"] = dbus.MakeVariant("separator")
	}
	if len(item.Children) > 0 {
		all["children-display"] = dbus.MakeVariant("submenu")
	}
	if len(names) == 0 {
		return all
	}
	filtered := make(map[string]dbus.Variant)
	for _, name := range names {
		if value, ok := all[name]; ok {
			filtered[name] = value
		}
	}
	return filtered
}
func (m *linuxDBusMenu) GetLayout(parent, depth int32, names []string) (uint32, linuxMenuLayout, *dbus.Error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	root := linuxMenuLayout{ID: parent, Properties: map[string]dbus.Variant{}, Children: []dbus.Variant{}}
	if parent == 0 {
		root.Properties["children-display"] = dbus.MakeVariant("submenu")
		if depth != 0 {
			for _, item := range m.items {
				root.Children = append(root.Children, dbus.MakeVariant(linuxLayout(item, depth-1, names)))
			}
		}
		return m.revision, root, nil
	}
	for _, item := range flattenLinuxMenu(m.items) {
		if item.ID == parent {
			return m.revision, linuxLayout(item, depth, names), nil
		}
	}
	return 0, root, dbus.MakeFailedError(fmt.Errorf("unknown menu item"))
}

func linuxLayout(item linuxMenuItem, depth int32, names []string) linuxMenuLayout {
	layout := linuxMenuLayout{item.ID, menuProperties(item, names), []dbus.Variant{}}
	if depth != 0 {
		for _, child := range item.Children {
			layout.Children = append(layout.Children, dbus.MakeVariant(linuxLayout(child, depth-1, names)))
		}
	}
	return layout
}
func (m *linuxDBusMenu) GetGroupProperties(ids []int32, names []string) ([]linuxMenuProperties, *dbus.Error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	result := []linuxMenuProperties{}
	for _, item := range flattenLinuxMenu(m.items) {
		match := len(ids) == 0
		for _, id := range ids {
			if id == item.ID {
				match = true
			}
		}
		if match {
			result = append(result, linuxMenuProperties{item.ID, menuProperties(item, names)})
		}
	}
	return result, nil
}
func (m *linuxDBusMenu) GetProperty(id int32, name string) (dbus.Variant, *dbus.Error) {
	_, layout, err := m.GetLayout(id, 0, []string{name})
	if err != nil {
		return dbus.MakeVariant(""), err
	}
	if value, ok := layout.Properties[name]; ok {
		return value, nil
	}
	return dbus.MakeVariant(""), dbus.MakeFailedError(fmt.Errorf("unknown property"))
}
func (m *linuxDBusMenu) Event(id int32, event string, data dbus.Variant, timestamp uint32) *dbus.Error {
	if id == 0 && event == "closed" {
		m.dispatch("menu-closed")
		return nil
	}
	if event != "clicked" {
		return nil
	}
	m.mu.RLock()
	action := ""
	for _, item := range flattenLinuxMenu(m.items) {
		if item.ID == id && item.Enabled {
			action = item.Action
			break
		}
	}
	m.mu.RUnlock()
	if action != "" {
		m.dispatch(action)
	}
	return nil
}
func (m *linuxDBusMenu) EventGroup(events []linuxMenuEvent) ([]int32, *dbus.Error) {
	for _, e := range events {
		_ = m.Event(e.ID, e.EventID, e.Data, e.Timestamp)
	}
	return []int32{}, nil
}
func (m *linuxDBusMenu) AboutToShow(id int32) (bool, *dbus.Error) { return false, nil }
func (m *linuxDBusMenu) AboutToShowGroup(ids []int32) ([]int32, []int32, *dbus.Error) {
	return []int32{}, []int32{}, nil
}
