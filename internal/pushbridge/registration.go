package pushbridge

import (
	"crypto/subtle"
	"errors"
	"slices"
	"strings"
	"time"
)

var (
	ErrRegistrationConflict  = errors.New("登记版本不匹配")
	ErrRegistrationForbidden = errors.New("无法确认登记归属")
	ErrRegistrationInvalid   = errors.New("登记参数无效")
)

// RegistrationChange 仅供已通过主机认证的登记请求使用。Version 是调用方最后观察的版本。
// Proof 为原票，绝不放入路由、状态响应或退役摘要。
type RegistrationChange struct {
	Proof       string
	OperationID string
	Version     int64
}

func (d Device) holds(proof string) bool {
	return proof != "" && subtle.ConstantTimeCompare([]byte(d.Ticket), []byte(proof)) == 1
}

// 存储沿用数组格式。摘要行没有顶层 id，旧版读取时会自动跳过，不占用登记名额。
type deviceRow struct {
	*Device
	Retired *retiredRegistration `json:"retired,omitempty"`
}

type retiredRegistration struct {
	ID        string    `json:"device_id"`
	CreatedBy string    `json:"created_by"`
	Version   int64     `json:"registration_version"`
	Until     time.Time `json:"until"`
}

const maxRetired = MaxDevices * 8

func (s *DeviceStore) pruneRetiredLocked(now time.Time) bool {
	before := len(s.retired)
	s.retired = slices.DeleteFunc(s.retired, func(retired retiredRegistration) bool { return !now.Before(retired.Until) })
	return before != len(s.retired)
}

func (s *DeviceStore) rememberLocked(d Device, now time.Time) {
	if d.Version == 0 {
		return
	}
	if len(s.retired) >= maxRetired {
		s.retired = s.retired[len(s.retired)-maxRetired+1:]
	}
	s.retired = append(s.retired, retiredRegistration{ID: d.ID, Version: d.Version, CreatedBy: d.CreatedBy, Until: now.Add(routeTTL)})
}

func (s *DeviceStore) removeLocked(d Device) (Device, bool, error) {
	oldRetired := s.retired
	s.rememberLocked(d, s.now())
	delete(s.devices, d.ID)
	if err := s.saveLocked(); err != nil {
		s.devices[d.ID] = d
		s.retired = oldRetired
		return Device{}, false, err
	}
	return d, true, nil
}

// registrationVersionLocked 拒绝被旧客户端降级的槽以及已注销订阅的迟到创建请求。
func (s *DeviceStore) registrationVersionLocked(id string, change *RegistrationChange) (int64, error) {
	var previous int64
	for _, retired := range s.retired {
		if retired.ID != id {
			continue
		}
		if change == nil || retired.CreatedBy == change.OperationID {
			return 0, ErrRegistrationConflict
		}
		previous = max(previous, retired.Version)
	}
	return previous, nil
}

func (d Device) sameRequest(other Device) bool {
	return d.holds(other.Ticket) && d.ExpiresAt.Equal(other.ExpiresAt) && d.Platform == other.Platform &&
		d.TerminalOnly == other.TerminalOnly && d.SupportsHolderWaiting == other.SupportsHolderWaiting &&
		d.SupportsDeepSeekMessages == other.SupportsDeepSeekMessages
}

func (s *DeviceStore) register(device Device, change *RegistrationChange) (Device, error) {
	if strings.TrimSpace(device.ID) == "" || strings.TrimSpace(device.Ticket) == "" {
		return Device{}, ErrRegistrationInvalid
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	s.pruneLocked(now)
	current, exists := s.devices[device.ID]
	if !exists && len(s.devices) >= MaxDevices {
		return Device{}, ErrTooManyDevices
	}
	previous, err := s.registrationVersionLocked(device.ID, change)
	if err != nil {
		return Device{}, err
	}
	device.Paused = false
	device.RegisteredAt = current.RegisteredAt
	device.SubscriptionID = current.SubscriptionID
	device.CreatedBy = current.CreatedBy
	device.Version = 0
	device.OperationID = ""
	if change != nil {
		if change.OperationID == "" || !device.TerminalOnly || !device.ExpiresAt.After(now) || change.Version < 0 {
			return Device{}, ErrRegistrationInvalid
		}
		// 响应丢失后，同一候选票和同一操作回读原结果。禁止同号异参。
		if exists && change.OperationID == current.OperationID {
			if current.sameRequest(device) {
				return current, nil
			}
			return Device{}, ErrRegistrationConflict
		}
		if exists && !current.holds(change.Proof) {
			return Device{}, ErrRegistrationForbidden
		}
		if change.Version != current.Version {
			return Device{}, ErrRegistrationConflict
		}
		device.Version = max(previous, current.Version) + 1
		device.OperationID = change.OperationID
		if current.Version == 0 {
			device.CreatedBy = change.OperationID
		}
	} else if current.Version != 0 {
		return Device{}, ErrRegistrationConflict
	}
	if current.Paused && current.holds(device.Ticket) {
		return Device{}, ErrRegistrationConflict
	}
	if !exists || device.RegisteredAt.IsZero() || current.Paused {
		// 暂停期间的历史没有投递资格，即便换票后也不补发。
		device.RegisteredAt = now
	}
	if device.SubscriptionID == "" {
		device.SubscriptionID, err = randomActionID()
		if err != nil {
			return Device{}, err
		}
	}
	device.RefreshedAt = now
	s.devices[device.ID] = device
	if err := s.saveLocked(); err != nil {
		if exists {
			s.devices[device.ID] = current
		} else {
			delete(s.devices, device.ID)
		}
		return Device{}, err
	}
	return device, nil
}

// Registration 在同一快照内区分缺失、退役和已占用。退役不再持有校验票据，只给出状态。
func (s *DeviceStore) Registration(id, proof string) (Device, string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(s.now())
	device, ok := s.devices[id]
	if !ok {
		for _, retired := range s.retired {
			if retired.ID == id {
				return Device{}, "retired", nil
			}
		}
		return Device{}, "missing", nil
	}
	if !device.holds(proof) {
		return Device{}, "", ErrRegistrationForbidden
	}
	return device, device.Status(), nil
}

func (s *DeviceStore) unregister(id string, change RegistrationChange) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(s.now())
	device, ok := s.devices[id]
	if !ok {
		return false, nil
	}
	if !device.holds(change.Proof) {
		return false, ErrRegistrationForbidden
	}
	if change.Version != device.Version || change.OperationID == device.OperationID {
		return false, ErrRegistrationConflict
	}
	_, removed, err := s.removeLocked(device)
	return removed, err
}

// applyRejection 和 RemoveIfTicket 一样，只有发送快照仍匹配才更新。即使换票前后
// Ticket 相同（只刷新能力），迟到的 v2 拒绝也不能影响新版本。
func (s *DeviceStore) applyRejection(sent Device, pause bool) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	current, ok := s.devices[sent.ID]
	if !ok || current.Version != sent.Version || current.SubscriptionID != sent.SubscriptionID || !current.holds(sent.Ticket) {
		return false, nil
	}
	if !pause {
		_, removed, err := s.removeLocked(current)
		return removed, err
	}
	if current.Paused {
		return false, nil
	}
	paused := current
	paused.Paused = true
	s.devices[current.ID] = paused
	if err := s.saveLocked(); err != nil {
		s.devices[current.ID] = current
		return false, err
	}
	return true, nil
}

func (m *Manager) RegisterV2(device Device, change RegistrationChange) (Device, error) {
	m.deviceLifecycle.Lock()
	defer m.deviceLifecycle.Unlock()
	registered, err := m.devices.register(device, &change)
	if err == nil {
		m.clearDeviceActions(device.ID)
	}
	return registered, err
}

func (m *Manager) UnregisterV2(id string, change RegistrationChange) error {
	m.deviceLifecycle.Lock()
	defer m.deviceLifecycle.Unlock()
	removed, err := m.devices.unregister(id, change)
	if removed {
		m.clearDeviceActions(id)
	}
	return err
}

func (m *Manager) clearDeviceActions(id string) {
	m.actions.RevokeDevice(id)
	m.liveActivities.RemoveDevice(id)
}
