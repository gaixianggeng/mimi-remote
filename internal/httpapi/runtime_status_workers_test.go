package httpapi

import (
	"context"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func TestRuntimeProbePublicationDoesNotBlockNextRefresh(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var workers runtimeProbeWorkers
		var calls atomic.Int32
		member := runtimeMemberProbe{time.Second, func(context.Context) runtimeAccountStatus {
			calls.Add(1)
			return runtimeAccountStatus{ID: "deepseek", Enabled: true, State: runtimeStateConnected}
		}}
		first := make(chan runtimeProbeObservation)
		if !workers.startMemberProbe(t.Context(), 0, member, first) {
			t.Fatal("first probe did not start")
		}
		defer func() {
			<-first
			workers.wg.Wait()
		}()
		// Hold the completed probe at publication while another refresh starts.
		synctest.Wait()
		placeholder := runtimeStatusResponse{Runtimes: []runtimeAccountStatus{
			{ID: "deepseek", Enabled: true, State: runtimeStateUnavailable},
		}}
		result := workers.collect(t.Context(), placeholder, map[string]runtimeMemberProbe{"deepseek": member})
		if !result.timelyRows || result.Runtimes[0].State != runtimeStateConnected || calls.Load() != 2 {
			t.Fatalf("completed probe blocked next refresh: result=%+v calls=%d", result, calls.Load())
		}
	})
}
