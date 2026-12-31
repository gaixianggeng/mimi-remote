package pushbridge

import (
	"errors"
	"maps"
	"sync"
)

// 仅保留进程内固定枚举计数。Provider 返回的原文、请求头和错误对象可能含敏感信息。
type deliveryStats struct {
	mu     sync.Mutex
	counts map[string]uint64
}

func (s *deliveryStats) count(key string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.counts == nil {
		s.counts = make(map[string]uint64)
	}
	s.counts[key]++
}

func (m *Manager) DeliveryStats() map[string]uint64 {
	m.stats.mu.Lock()
	defer m.stats.mu.Unlock()
	snapshot := maps.Clone(m.stats.counts)
	if snapshot == nil {
		snapshot = make(map[string]uint64)
	}
	if n := m.routes.evictions.Load(); n > 0 {
		snapshot["route_evicted"] = n
	}
	if n := m.routes.writeFailures.Load(); n > 0 {
		snapshot["route_write_failed"] = n
	}
	return snapshot
}

func (m *Manager) recordDelivery(sent Device, err error) {
	result := "unknown"
	switch {
	case err == nil:
		result = "accepted"
	case errors.Is(err, ErrInvalidTicket):
		result = "invalid_ticket"
	case errors.Is(err, errTicketRevoked):
		result = "ticket_revoked"
	case errors.Is(err, ErrDeviceUnregistered):
		result = "unregistered"
	case errors.Is(err, errProviderLimited):
		result = "rate_limited"
	case errors.Is(err, errProviderRejected):
		result = "provider_rejected"
	case errors.Is(err, errAPNsTransient):
		result = "apns_transient"
	case errors.Is(err, errAPNsRejected):
		result = "apns_rejected"
	}
	m.stats.count(result)
	pause := errors.Is(err, ErrInvalidTicket)
	if !pause && !errors.Is(err, ErrDeviceUnregistered) {
		return
	}
	m.deviceLifecycle.Lock()
	defer m.deviceLifecycle.Unlock()
	changed, saveErr := m.devices.applyRejection(sent, pause)
	switch {
	case saveErr != nil:
		m.stats.count("registration_write_failed")
	case !changed:
		m.stats.count("stale_rejection")
	default:
		m.clearDeviceActions(sent.ID)
		if pause {
			m.stats.count("paused")
		} else {
			m.stats.count("retired")
		}
	}
}
