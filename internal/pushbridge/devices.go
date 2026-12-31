package pushbridge

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// 设备注册表。agentd 只保存 Push Ticket（对它是不透明密文）、device_id、到期
// 时间和最近刷新时间；它看不到里面的 APNs Device Token。
//
// 这份数据需要跨 agentd 重启存活，否则每次重启都要等 App 前台才能恢复提醒。
// 动作句柄则相反 —— 那部分绝不持久化。
const (
	MaxDevices      = 8
	deviceFileMode  = 0o600
	deviceDirMode   = 0o700
	minRefreshAhead = 7 * 24 * time.Hour
)

var ErrTooManyDevices = errors.New("已注册设备数量达到上限")

type Device struct {
	ID                    string    `json:"id"`
	Ticket                string    `json:"ticket"`
	Platform              string    `json:"platform,omitempty"`
	TerminalOnly          bool      `json:"terminal_only,omitempty"`
	SupportsHolderWaiting bool      `json:"supports_holder_waiting,omitempty"`
	ExpiresAt             time.Time `json:"expires_at"`
	RegisteredAt          time.Time `json:"registered_at"`
	RefreshedAt           time.Time `json:"refreshed_at"`
	// SupportsDeepSeekMessages 由能解码 runtime=deepseek 的 App 声明。旧版 App 包里
	// 没有对应的标题文案，系统会把本地化 key 原样显示在锁屏上，所以不能发给它们。
	SupportsDeepSeekMessages bool `json:"supports_deepseek_messages,omitempty"`
	Paused                   bool `json:"paused,omitempty"`
	// 订阅编号只在本机用于校验旧卡片，换票时保留，注销后重建时更新。
	SubscriptionID string `json:"subscription_id,omitempty"`
	Version        int64  `json:"registration_version,omitempty"`
	OperationID    string `json:"operation_id,omitempty"`
	CreatedBy      string `json:"created_by,omitempty"`
}

// acceptsMessage 按设备声明的能力过滤回复提醒；Codex/Claude 终态对所有设备开放。
func (d Device) acceptsMessage(message Message) bool {
	if !message.CompletedAt.IsZero() && (d.RegisteredAt.IsZero() || !message.CompletedAt.After(d.RegisteredAt)) {
		return false
	}
	if d.TerminalOnly && (message.Intermediate || !isTerminalEvent(message.Event)) {
		return false
	}
	if message.Event == EventHolderWaiting && !d.SupportsHolderWaiting {
		return false
	}
	if message.Runtime == RuntimeDeepSeek && !d.SupportsDeepSeekMessages {
		return false
	}
	return true
}

// NeedsRefresh 让 App 在 Ticket 剩余不足一周时前台刷新，而不是等它过期后
// 悄悄失去提醒能力。
func (d Device) NeedsRefresh(now time.Time) bool {
	return d.Paused || d.ExpiresAt.Sub(now) < minRefreshAhead
}

func (d Device) Status() string {
	if d.Paused {
		return "paused"
	}
	return "active"
}

type DeviceStore struct {
	path    string
	mu      sync.Mutex
	devices map[string]Device
	retired []retiredRegistration
	now     func() time.Time
}

func NewDeviceStore(path string) (*DeviceStore, error) {
	store := &DeviceStore{path: path, devices: map[string]Device{}, now: time.Now}
	if err := store.load(); err != nil {
		return nil, err
	}
	return store, nil
}

func (s *DeviceStore) load() error {
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	var devices []deviceRow
	if err := json.Unmarshal(raw, &devices); err != nil {
		// 文件损坏时按空注册表继续：提醒能力可以重新注册，但 agentd 不能起不来。
		return nil
	}
	for _, row := range devices {
		if row.Retired != nil {
			s.retired = append(s.retired, *row.Retired)
			continue
		}
		device := row.Device
		if device == nil || strings.TrimSpace(device.ID) == "" || device.Ticket == "" {
			continue
		}
		s.devices[device.ID] = *device
	}
	return nil
}

func (s *DeviceStore) saveLocked() error {
	devices := make([]deviceRow, 0, len(s.devices)+len(s.retired))
	for _, device := range s.devices {
		devices = append(devices, deviceRow{Device: &device})
	}
	sort.Slice(devices, func(i, j int) bool { return devices[i].ID < devices[j].ID })
	for i := range s.retired {
		devices = append(devices, deviceRow{Retired: &s.retired[i]})
	}
	encoded, err := json.MarshalIndent(devices, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.path), deviceDirMode); err != nil {
		return err
	}
	// 先写临时文件再原子替换，避免崩溃时留下半截注册表。
	temporary := s.path + ".tmp"
	if err := os.WriteFile(temporary, encoded, deviceFileMode); err != nil {
		return err
	}
	return os.Rename(temporary, s.path)
}

// Register 新增或刷新一台设备。同一 device_id 重复注册即为刷新，旧 Ticket
// 由调用方负责请求 Provider 撤销。
func (s *DeviceStore) Register(device Device) (Device, error) {
	return s.register(device, nil)
}

// Remove 是「关闭开关」的落点：删除本地 Ticket，让 agentd 立刻停止推送。
// 调用方仍应请求 Provider 把旧 Ticket ID 加入撤销表。
func (s *DeviceStore) Remove(deviceID string) (Device, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	device, ok := s.devices[deviceID]
	if !ok {
		return Device{}, false, nil
	}
	if device.Version != 0 {
		return Device{}, false, ErrRegistrationConflict
	}
	return s.removeLocked(device)
}

// RemoveIfTicket 只在本地记录仍是这张 Ticket 时删除。投递失败回报的是发出请求时的
// 快照；期间手机可能已用新 Ticket 重新注册同一个设备 ID，不能把新注册一并删掉。
func (s *DeviceStore) RemoveIfTicket(deviceID string, ticket string) (Device, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	device, ok := s.devices[deviceID]
	if !ok || device.Version != 0 || !device.holds(ticket) {
		return Device{}, false, nil
	}
	return s.removeLocked(device)
}

func (s *DeviceStore) Get(deviceID string) (Device, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(s.now())
	device, ok := s.devices[deviceID]
	return device, ok
}

// Active 返回仍可投递的设备。过期 Ticket 不参与推送，也不再自动续期。
func (s *DeviceStore) Active() []Device {
	return s.list(false)
}

// LegacyStatus 包含暂停登记，旧版发现失效后可换票。v2 只按归属单独查询。
func (s *DeviceStore) LegacyStatus() []Device {
	return s.list(true)
}

func (s *DeviceStore) list(legacyStatus bool) []Device {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	s.pruneLocked(now)
	devices := make([]Device, 0, len(s.devices))
	for _, device := range s.devices {
		if (legacyStatus && device.Version != 0) || (!legacyStatus && device.Paused) {
			continue
		}
		devices = append(devices, device)
	}
	sort.Slice(devices, func(i, j int) bool { return devices[i].ID < devices[j].ID })
	return devices
}

func (s *DeviceStore) pruneLocked(now time.Time) {
	changed := s.pruneRetiredLocked(now)
	for id, device := range s.devices {
		if !device.ExpiresAt.IsZero() && !now.Before(device.ExpiresAt) {
			s.rememberLocked(device, now)
			delete(s.devices, id)
			changed = true
		}
	}
	if changed {
		// 忽略保存错误：内存视图已经正确，下一次写入会重试。
		_ = s.saveLocked()
	}
}
