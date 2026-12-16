package main

import (
	"log"
	"sync"
	"time"
)

const (
	codexRetryMin = time.Second
	codexRetryMax = 30 * time.Second
)

// 只有 Windows 受管进程归 agentd 所有。共享 resident 继续由原有 transport 按需连接。
func (s *optionalCodex) superviseManaged() {
	defer close(s.managedDone)
	firstAttemptDone := sync.OnceFunc(func() { close(s.done) })
	defer firstAttemptDone()

	delay := codexRetryMin
	for s.ctx.Err() == nil {
		r, _ := s.prepare(s.ctx)
		s.mu.Lock()
		s.runtime = r
		s.mu.Unlock()
		firstAttemptDone()
		if r != nil && r.managedWS != nil {
			readyAt := time.Now()
			select {
			case <-s.ctx.Done():
				return // Shutdown 回收最后一次发布的进程。
			case <-r.managedWS.Done():
			}
			if time.Since(readyAt) >= codexRetryMax {
				delay = codexRetryMin
			}
		}
		if s.ctx.Err() != nil {
			return
		}
		log.Printf("Codex app-server unavailable, retry in %s", delay)
		timer := time.NewTimer(delay)
		select {
		case <-s.ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		delay = min(2*delay, codexRetryMax)
	}
}
