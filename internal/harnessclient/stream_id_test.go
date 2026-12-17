package harnessclient

import (
	"strconv"
	"strings"
	"testing"
)

func TestStreamIDConcurrent(t *testing.T) {
	const count = 128
	ids := make(chan string, count)
	for range count {
		go func() { ids <- newStreamID("$session/follow") }()
	}
	seen := make(map[uint64]bool, count)
	for range count {
		id := <-ids
		suffix, ok := strings.CutPrefix(id, "session-follow-")
		n, err := strconv.ParseUint(suffix, 10, 64)
		if !ok || err != nil || seen[n] {
			t.Fatalf("invalid or duplicate stream ID %q", id)
		}
		seen[n] = true
	}
}

func BenchmarkStreamID(b *testing.B) {
	for _, endpoint := range []string{EndpointEvents, MethodSessionFollow} {
		b.Run(endpoint, func(b *testing.B) {
			for b.Loop() {
				newStreamID(endpoint)
			}
		})
	}
}
