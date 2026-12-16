package networkaccess

import (
	"context"
	"errors"
	"net"
	"testing"
	"testing/synctest"
)

func TestLANGateRevokesExistingSocketsAndPreservesOtherTransports(t *testing.T) {
	code := ""
	gate := NewLANGate(func(context.Context) string { return code })
	policy := Policy{LAN: true, Tailscale: true}
	connect := func(local, remote string, allowed bool) *testConn {
		t.Helper()
		raw := &testConn{local: &net.TCPAddr{IP: net.ParseIP(local)}, remote: &net.TCPAddr{IP: net.ParseIP(remote)}}
		l := WrapWithLANGate(&testListener{conns: []net.Conn{raw}}, policy, gate).(*policyListener)
		l.tunnelAddress = func(ip net.IP) bool { return ip.Equal(net.ParseIP("100.64.0.2")) }
		c, err := l.Accept()
		if allowed {
			if err != nil || raw.closed || c == nil {
				t.Fatalf("socket rejected: %v", err)
			}
			t.Cleanup(func() { _ = c.Close() })
		} else if !errors.Is(err, net.ErrClosed) || !raw.closed || c != nil {
			t.Fatal("socket was not closed before dispatch")
		}
		return raw
	}
	lan := func(ok bool) *testConn { return connect("192.168.50.1", "192.168.50.2", ok) }
	lan(false)
	local := connect("127.0.0.1", "127.0.0.1", true)
	tunnel := connect("100.64.0.2", "100.64.0.3", true)
	connect("100.64.0.8", "100.64.0.9", false)
	gate.Invalidate(true)
	for _, denial := range []string{"lan_public_network_blocked", "lan_firewall_blocked", "probe_timeout"} {
		code = ""
		if c := gate.Confirm(context.Background()); c != "" {
			t.Fatal(c)
		}
		active := lan(true)
		code = denial
		if c := gate.Confirm(context.Background()); c != denial || !active.closed {
			t.Fatalf("denial %q did not revoke existing LAN socket (code %q)", denial, c)
		}
		lan(false)
		if local.closed || tunnel.closed {
			t.Fatal("LAN denial disconnected an eligible transport")
		}
	}
	code = ""
	if c := gate.Confirm(context.Background()); c != "" {
		t.Fatal(c)
	}
	again := lan(true)
	gate.Invalidate(false)
	if !again.closed || gate.Confirm(context.Background()) == "" {
		t.Fatal("lost watcher retained grant")
	}
}

func TestTunnelDestinationRejectsPhysicalAndAmbiguousAssignments(t *testing.T) {
	ip := net.ParseIP("100.64.0.8")
	addrs := func(*net.Interface) ([]net.Addr, error) {
		return []net.Addr{&net.IPNet{IP: ip, Mask: net.CIDRMask(24, 32)}}, nil
	}
	tunnel := net.Interface{Name: "Tailscale", Flags: net.FlagUp}
	physical := net.Interface{Name: "Ethernet", Flags: net.FlagUp}
	if !assignedToTunnel(ip, []net.Interface{tunnel}, addrs) ||
		assignedToTunnel(ip, []net.Interface{physical}, addrs) ||
		assignedToTunnel(ip, []net.Interface{tunnel, physical}, addrs) {
		t.Fatal("only an unambiguous live tunnel may bypass Windows LAN policy")
	}
}

func TestLANGateIgnoresProbeForPriorNetworkGeneration(t *testing.T) {
	started, done := make(chan struct{}), make(chan struct{})
	gate := NewLANGate(func(context.Context) string { close(started); <-done; return "" })
	gate.Invalidate(true)
	result := make(chan string, 1)
	go func() { result <- gate.Confirm(context.Background()) }()
	<-started
	gate.Invalidate(true)
	close(done)
	if <-result == "" || gate.admit(&testConn{}) != nil {
		t.Fatal("old Private result reopened LAN after a network event")
	}
}

func TestLANGateWaiterCancelPreservesLiveSocketsAndActiveProbe(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		started, release := make(chan struct{}), make(chan struct{})
		blockNext := false
		gate := NewLANGate(func(context.Context) string {
			if blockNext {
				close(started)
				<-release
			}
			return ""
		})
		gate.Invalidate(true)
		if got := gate.Confirm(context.Background()); got != "" {
			t.Fatalf("initial confirm=%q, want empty", got)
		}
		active := &testConn{}
		admitted := gate.admit(active)
		if admitted == nil {
			t.Fatal("expected live LAN connection to be admitted")
		}
		defer func() { _ = admitted.Close() }()

		blockNext = true
		ownerResult := make(chan string, 1)
		go func() { ownerResult <- gate.Confirm(context.Background()) }()
		<-started

		waiterCtx, cancelWaiter := context.WithCancel(context.Background())
		waiterResult := make(chan string, 1)
		go func() { waiterResult <- gate.Confirm(waiterCtx) }()
		// Ensure the waiter goroutine is durably blocked on g.slot before canceling.
		synctest.Wait()
		cancelWaiter()

		if got := <-waiterResult; got != "probe_timeout" {
			t.Fatalf("canceled waiter=%q, want probe_timeout", got)
		}
		if active.closed || gate.Diagnostic() != "" {
			t.Fatalf("waiter cancel revoked healthy gate: closed=%t diagnostic=%q", active.closed, gate.Diagnostic())
		}

		close(release)
		if got := <-ownerResult; got != "" {
			t.Fatalf("active probe=%q after waiter cancel, want empty", got)
		}
		if active.closed || gate.Diagnostic() != "" {
			t.Fatalf("active probe did not preserve healthy gate: closed=%t diagnostic=%q", active.closed, gate.Diagnostic())
		}
	})
}

func TestLANGateOwnerCancelFailsClosedWithoutRevokingHealthyGate(t *testing.T) {
	started := make(chan struct{})
	probeMode := "allow"
	gate := NewLANGate(func(ctx context.Context) string {
		switch probeMode {
		case "wait_cancel":
			close(started)
			<-ctx.Done()
			return "probe_timeout"
		case "timeout":
			return "probe_timeout"
		default:
			return ""
		}
	})
	gate.Invalidate(true)
	if got := gate.Confirm(context.Background()); got != "" {
		t.Fatalf("initial confirm=%q, want empty", got)
	}
	active := &testConn{}
	admitted := gate.admit(active)
	if admitted == nil {
		t.Fatal("expected live LAN connection to be admitted")
	}
	defer func() { _ = admitted.Close() }()

	probeMode = "wait_cancel"
	ownerCtx, cancelOwner := context.WithCancel(context.Background())
	ownerResult := make(chan string, 1)
	go func() { ownerResult <- gate.Confirm(ownerCtx) }()
	<-started
	cancelOwner()

	if got := <-ownerResult; got != "probe_timeout" {
		t.Fatalf("canceled owner=%q, want probe_timeout", got)
	}
	if active.closed || gate.Diagnostic() != "" {
		t.Fatalf("caller cancel revoked healthy gate: closed=%t diagnostic=%q", active.closed, gate.Diagnostic())
	}

	// A genuine internal probe timeout (non-canceled caller context) must still fail closed and revoke sockets.
	probeMode = "timeout"
	if got := gate.Confirm(context.Background()); got != "probe_timeout" || !active.closed || gate.Diagnostic() != "probe_timeout" {
		t.Fatalf("internal probe timeout did not revoke gate: got=%q closed=%t diagnostic=%q", got, active.closed, gate.Diagnostic())
	}
}
