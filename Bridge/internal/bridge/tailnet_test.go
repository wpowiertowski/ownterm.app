package bridge

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
)

func TestStoppedTailnet(t *testing.T) {
	var node Tailnet
	ctx := context.Background()
	if st := node.Status(ctx); st.Started || st.State != "Stopped" || st.Error != "" {
		t.Errorf("status of a stopped node: %+v", st)
	}
	for name, err := range map[string]error{
		"Login":  node.Login(ctx),
		"Logout": node.Logout(ctx),
		"Rebind": node.Rebind(ctx),
	} {
		if !errors.Is(err, ErrTailnetStopped) {
			t.Errorf("%s on a stopped node: %v", name, err)
		}
	}
	if _, err := node.Dial(ctx, "tcp", "host:22"); !errors.Is(err, ErrTailnetStopped) {
		t.Errorf("Dial on a stopped node: %v", err)
	}
	if _, err := node.NetworkChanged(ctx, "en0"); !errors.Is(err, ErrTailnetStopped) {
		t.Errorf("NetworkChanged on a stopped node: %v", err)
	}
	if err := node.Stop(); err != nil {
		t.Errorf("Stop on a stopped node: %v", err)
	}
	if err := node.Start("", "host"); err == nil {
		t.Error("Start accepted an empty state directory")
	}
}

func TestTailnetStatusFromBackend(t *testing.T) {
	expiry := time.Date(2027, 6, 30, 12, 0, 0, 0, time.UTC)
	st := &ipnstate.Status{
		BackendState:   "Running",
		TailscaleIPs:   []netip.Addr{netip.MustParseAddr("100.64.0.7")},
		CurrentTailnet: &ipnstate.TailnetStatus{Name: "example.org", MagicDNSSuffix: "tail1234.ts.net"},
		Self:           &ipnstate.PeerStatus{DNSName: "ownterm-iphone.tail1234.ts.net.", KeyExpiry: &expiry},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): {DNSName: "zeta.tail1234.ts.net.", OS: "linux", Online: true},
			key.NewNode().Public(): {DNSName: "alpha.tail1234.ts.net.", OS: "macOS"},
			key.NewNode().Public(): {DNSName: "shared.other.ts.net."},
			key.NewNode().Public(): {DNSName: "sharee.tail1234.ts.net.", ShareeNode: true},
			key.NewNode().Public(): {HostName: "no-dns-name"},
		},
	}
	got := tailnetStatus(st)
	if !got.Started || got.State != "Running" || got.Tailnet != "example.org" || got.SelfName != "ownterm-iphone" {
		t.Errorf("node fields: %+v", got)
	}
	if len(got.IPs) != 1 || got.IPs[0] != "100.64.0.7" || got.KeyExpiry == nil || !got.KeyExpiry.Equal(expiry) {
		t.Errorf("addresses or expiry: %+v", got)
	}
	want := []TailnetPeer{
		{Name: "alpha", DNSName: "alpha.tail1234.ts.net", OS: "macOS"},
		{Name: "shared.other.ts.net", DNSName: "shared.other.ts.net"},
		{Name: "zeta", DNSName: "zeta.tail1234.ts.net", OS: "linux", Online: true},
	}
	if len(got.Peers) != len(want) {
		t.Fatalf("peers: %+v", got.Peers)
	}
	for i := range want {
		if got.Peers[i] != want[i] {
			t.Errorf("peer %d: got %+v, want %+v", i, got.Peers[i], want[i])
		}
	}
}

// TestTailnetLive starts a real node and waits for Tailscale's control server
// to offer a sign-in page. It contacts Tailscale, so it runs only on request:
//
//	OWNTERM_TAILNET_LIVE=1 go test -run TestTailnetLive -v ./internal/bridge
//
// It does not sign in, so it needs no account and leaves no device behind.
func TestTailnetLive(t *testing.T) {
	if os.Getenv("OWNTERM_TAILNET_LIVE") == "" {
		t.Skip("set OWNTERM_TAILNET_LIVE=1 to contact Tailscale's control server")
	}
	var node Tailnet
	started := time.Now()
	if err := node.Start(t.TempDir(), "ownterm-live-test"); err != nil {
		t.Fatal(err)
	}
	defer node.Stop()
	t.Logf("Start returned after %v", time.Since(started))

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	for {
		st := node.Status(ctx)
		if st.State == "NeedsLogin" && st.AuthURL != "" {
			t.Logf("sign-in page offered after %v", time.Since(started))
			break
		}
		select {
		case <-ctx.Done():
			t.Fatalf("no sign-in page within the deadline; last status %+v", st)
		case <-time.After(200 * time.Millisecond):
		}
	}
	dialStarted := time.Now()
	if _, err := node.Dial(ctx, "tcp", "no-such-host:22"); !errors.Is(err, ErrTailnetNeedsLogin) {
		t.Errorf("Dial on a signed-out node: %v", err)
	}
	if waited := time.Since(dialStarted); waited > 2*time.Second {
		t.Errorf("Dial on a signed-out node took %v; it must fail at once", waited)
	}
	if err := node.Rebind(ctx); err != nil {
		t.Errorf("Rebind: %v", err)
	}
	// With no interface named, and with one that does not exist: neither may
	// fail or hold the call up for longer than the wait for the monitor.
	for _, name := range []string{"", "ownterm-no-such-interface0"} {
		started := time.Now()
		change, err := node.NetworkChanged(ctx, name)
		if err != nil {
			t.Errorf("NetworkChanged(%q): %v", name, err)
		}
		if waited := time.Since(started); waited > networkChangeWait+2*time.Second {
			t.Errorf("NetworkChanged(%q) took %v", name, waited)
		}
		t.Logf("NetworkChanged(%q): %+v", name, change)
	}
	if err := node.Stop(); err != nil {
		t.Errorf("Stop: %v", err)
	}
	if st := node.Status(ctx); st.Started {
		t.Errorf("status after Stop: %+v", st)
	}
}
