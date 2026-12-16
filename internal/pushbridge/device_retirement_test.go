package pushbridge

import (
	"testing"
	"time"
)

// TLA+ PushDeviceRetirementOwnership：注销按设备 ID 依次删除登记、句柄和活动票据。
// 同 ID 的新登记及其活动票据若在中间完成，旧注销不能把它们删掉。
func TestRetireDeviceCannotDeleteReplacementActivityTicket(t *testing.T) {
	h := newLAHarness(t, "device-1")
	h.register("device-1", ActivityTicketStart, "old-start", "")
	expires := time.Now().Add(30 * 24 * time.Hour)
	replaced := make(chan error, 1)
	retireDeviceAfterRemove = func() {
		go func() {
			if _, err := h.manager.RegisterDevice(Device{ID: "device-1", Ticket: "mpt1.1.notify-new", ExpiresAt: expires}); err != nil {
				replaced <- err
				return
			}
			_, err := h.engine.Register("device-1", ActivityTicketStart, ActivityTicket{
				Ticket: "new-start", ExpiresAt: h.clock.Now().Add(20 * time.Hour),
			})
			replaced <- err
		}()
		// 给替代登记足够时间插入退役中间；串行实现会让它等到退役结束。
		select {
		case err := <-replaced:
			replaced <- err
		case <-time.After(100 * time.Millisecond):
		}
	}
	t.Cleanup(func() { retireDeviceAfterRemove = nil })

	if err := h.manager.RetireDevice("device-1"); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-replaced:
		if err != nil {
			t.Fatalf("替代登记失败：%v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("替代登记没有完成")
	}
	if !h.manager.deviceActive("device-1") {
		t.Fatal("替代设备登记被旧注销删除")
	}
	if start, _ := h.engine.TicketStatus("device-1"); !start {
		t.Fatal("替代设备的活动票据被旧注销删除")
	}
}
