package tailscaleinfo

import (
	"context"
	"slices"
	"sync"
	"testing"
	"time"
)

const (
	benchTailscaleLookupDelay = 50 * time.Millisecond
	benchTailscaleWarmupCalls = 32
	benchTailscaleWarmSamples = 256
)

func nearestRankPercentile(ordered []time.Duration, p int) time.Duration {
	idx := (len(ordered)*p+99)/100 - 1
	if idx < 0 {
		idx = 0
	}
	if idx >= len(ordered) {
		idx = len(ordered) - 1
	}
	return ordered[idx]
}

func reportTailscaleLatencyPercentiles(b *testing.B, samples []time.Duration) {
	b.Helper()
	if len(samples) == 0 {
		return
	}
	ordered := slices.Clone(samples)
	slices.Sort(ordered)
	p50 := nearestRankPercentile(ordered, 50)
	p95 := nearestRankPercentile(ordered, 95)
	b.ReportMetric(float64(p50)/float64(time.Millisecond), "p50-ms/op")
	b.ReportMetric(float64(p95)/float64(time.Millisecond), "p95-ms/op")
	b.ReportMetric(float64(len(ordered)), "samples")
}

// BenchmarkTailscaleResolverStaleTTL 为 M1.1（O3a）提供离线确定性基线：
// 模拟 50ms Tailscale CLI 延迟，分别采集冷态、热态、单路过期态与 8 并发过期态的
// 均值（ns/op）与逐请求分位数（p50-ms/op、p95-ms/op）。
func BenchmarkTailscaleResolverStaleTTL(b *testing.B) {
	ctx := context.Background()
	wantHost := Host{
		DNSName:    "bench-host.tail.ts.net",
		DeviceName: "bench-host",
	}
	slowLookup := func(context.Context) Host {
		time.Sleep(benchTailscaleLookupDelay)
		return wantHost
	}

	b.Run("cold", func(b *testing.B) {
		samples := make([]time.Duration, 0, 64)
		b.ReportAllocs()
		for b.Loop() {
			b.StopTimer()
			resolver := newResolver(time.Minute, slowLookup)
			b.StartTimer()

			started := time.Now()
			got := resolver.Lookup(ctx)
			elapsed := time.Since(started)

			b.StopTimer()
			if got != wantHost {
				b.Fatalf("cold lookup returned %+v, want %+v", got, wantHost)
			}
			samples = append(samples, elapsed)
			b.StartTimer()
		}
		reportTailscaleLatencyPercentiles(b, samples)
	})

	b.Run("warm", func(b *testing.B) {
		resolver := newResolver(time.Hour, slowLookup)
		if got := resolver.Lookup(ctx); got != wantHost {
			b.Fatalf("warmup lookup returned %+v, want %+v", got, wantHost)
		}
		for range benchTailscaleWarmupCalls {
			_ = resolver.Lookup(ctx)
		}

		b.ReportAllocs()
		for b.Loop() {
			if got := resolver.Lookup(ctx); got != wantHost {
				b.Fatalf("warm lookup returned %+v, want %+v", got, wantHost)
			}
		}

		// 在计时循环外采集固定批逐请求样本，避免 time.Now() 扭曲纳秒级热态 ns/op。
		samples := make([]time.Duration, benchTailscaleWarmSamples)
		for i := range samples {
			started := time.Now()
			_ = resolver.Lookup(ctx)
			samples[i] = time.Since(started)
		}
		reportTailscaleLatencyPercentiles(b, samples)
	})

	b.Run("stale/c1", func(b *testing.B) {
		resolver := newResolver(time.Minute, slowLookup)
		if got := resolver.Lookup(ctx); got != wantHost {
			b.Fatalf("initial lookup returned %+v, want %+v", got, wantHost)
		}
		samples := make([]time.Duration, 0, 64)

		b.ReportAllocs()
		for b.Loop() {
			b.StopTimer()
			resolver.mu.Lock()
			resolver.expiresAt = time.Now().Add(-time.Second)
			resolver.mu.Unlock()
			b.StartTimer()

			started := time.Now()
			got := resolver.Lookup(ctx)
			elapsed := time.Since(started)

			b.StopTimer()
			if got != wantHost {
				b.Fatalf("stale lookup returned %+v, want %+v", got, wantHost)
			}
			samples = append(samples, elapsed)
			b.StartTimer()
		}
		reportTailscaleLatencyPercentiles(b, samples)
	})

	b.Run("stale/c8", func(b *testing.B) {
		const concurrency = 8
		resolver := newResolver(time.Minute, slowLookup)
		if got := resolver.Lookup(ctx); got != wantHost {
			b.Fatalf("initial lookup returned %+v, want %+v", got, wantHost)
		}
		samples := make([]time.Duration, 0, 128)
		batch := make([]time.Duration, concurrency)
		results := make([]Host, concurrency)

		b.ReportAllocs()
		for b.Loop() {
			b.StopTimer()
			resolver.mu.Lock()
			resolver.expiresAt = time.Now().Add(-time.Second)
			resolver.mu.Unlock()
			startGate := make(chan struct{})
			var readyWG sync.WaitGroup
			var doneWG sync.WaitGroup
			readyWG.Add(concurrency)
			doneWG.Add(concurrency)
			for i := range concurrency {
				go func(idx int) {
					defer doneWG.Done()
					readyWG.Done()
					<-startGate
					started := time.Now()
					results[idx] = resolver.Lookup(ctx)
					batch[idx] = time.Since(started)
				}(i)
			}
			readyWG.Wait()
			b.StartTimer()

			close(startGate)
			doneWG.Wait()

			b.StopTimer()
			for i, got := range results {
				if got != wantHost {
					b.Fatalf("concurrent stale lookup[%d] returned %+v, want %+v", i, got, wantHost)
				}
			}
			samples = append(samples, batch...)
			b.StartTimer()
		}
		reportTailscaleLatencyPercentiles(b, samples)
	})
}
