package bridge

import (
	"context"
	"errors"
	"net"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"tailscale.com/envknob"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tsnet"
)

// Tailnet is the embedded Tailscale node (docs/ARCHITECTURE.md, section 4.3).
//
// This is the version for spike S1: it answers whether a tsnet node works
// inside an iOS app and survives suspension. Node state is kept in files under
// the directory given to Start; the Keychain-backed store of the plan replaces
// that once the spike's results are in.
type Tailnet struct {
	mu  sync.Mutex
	srv *tsnet.Server
}

var (
	// ErrTailnetStopped is returned by calls that need a started node.
	ErrTailnetStopped = errors.New("tailnet node is not started")
	// ErrTailnetNeedsLogin is returned by Dial while the node is signed out.
	ErrTailnetNeedsLogin = errors.New("tailnet node needs a sign-in")
	// ErrTailnetNeedsApproval is returned by Dial while the node waits for an
	// administrator of the tailnet to approve it.
	ErrTailnetNeedsApproval = errors.New("tailnet node is waiting for approval by a tailnet administrator")
)

// TailnetPeer is another device in the tailnet.
type TailnetPeer struct {
	// Name is the MagicDNS name without the tailnet suffix: what the user types.
	Name    string `json:"name"`
	DNSName string `json:"dnsName"`
	OS      string `json:"os,omitempty"`
	Online  bool   `json:"online"`
}

// TailnetStatus describes the node, in the form the C API returns it.
type TailnetStatus struct {
	Started bool `json:"started"`
	// State is tsnet's backend state: NoState, NeedsLogin, NeedsMachineAuth,
	// Starting, Running or Stopped.
	State string `json:"state"`
	// AuthURL is the page to open while State is NeedsLogin.
	AuthURL   string        `json:"authURL,omitempty"`
	Tailnet   string        `json:"tailnet,omitempty"`
	SelfName  string        `json:"selfName,omitempty"`
	IPs       []string      `json:"ips,omitempty"`
	KeyExpiry *time.Time    `json:"keyExpiry,omitempty"`
	Health    []string      `json:"health,omitempty"`
	Peers     []TailnetPeer `json:"peers,omitempty"`
	Error     string        `json:"error,omitempty"`
}

// Start creates the node and begins connecting. It returns once the node is
// initialised, not once it is running: sign-in may still be needed, which
// Status reports. Starting a started node does nothing.
func (t *Tailnet) Start(stateDir, hostname string) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.srv != nil {
		return nil
	}
	if stateDir == "" || hostname == "" {
		return errors.New("tailnet: state directory and hostname are required")
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return err
	}
	// OwnTerm sends no logs to Tailscale (docs/ARCHITECTURE.md, threat T12). The
	// archive is also built with ts_omit_logtail, which removes the uploader.
	envknob.SetNoLogsNoSupport()

	srv := &tsnet.Server{Dir: stateDir, Hostname: hostname}
	if err := srv.Start(); err != nil {
		srv.Close()
		return err
	}
	t.srv = srv
	return nil
}

// Stop shuts the node down. Its state stays on disk, so a later Start does not
// need a new sign-in.
func (t *Tailnet) Stop() error {
	t.mu.Lock()
	srv := t.srv
	t.srv = nil
	t.mu.Unlock()
	if srv == nil {
		return nil
	}
	return srv.Close()
}

func (t *Tailnet) server() (*tsnet.Server, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.srv == nil {
		return nil, ErrTailnetStopped
	}
	return t.srv, nil
}

// Status reports the node's state. It does not fail: a node that is not
// started has state Stopped, and other problems are in the Error field.
func (t *Tailnet) Status(ctx context.Context) TailnetStatus {
	srv, err := t.server()
	if err != nil {
		return TailnetStatus{State: "Stopped"}
	}
	lc, err := srv.LocalClient()
	if err != nil {
		return TailnetStatus{Started: true, State: "NoState", Error: err.Error()}
	}
	st, err := lc.Status(ctx)
	if err != nil {
		return TailnetStatus{Started: true, State: "NoState", Error: err.Error()}
	}
	return tailnetStatus(st)
}

func tailnetStatus(st *ipnstate.Status) TailnetStatus {
	out := TailnetStatus{
		Started: true,
		State:   st.BackendState,
		AuthURL: st.AuthURL,
		Health:  st.Health,
	}
	suffix := ""
	if st.CurrentTailnet != nil {
		out.Tailnet = st.CurrentTailnet.Name
		suffix = st.CurrentTailnet.MagicDNSSuffix
	}
	for _, ip := range st.TailscaleIPs {
		out.IPs = append(out.IPs, ip.String())
	}
	if st.Self != nil {
		out.SelfName = shortName(st.Self.DNSName, suffix)
		out.KeyExpiry = st.Self.KeyExpiry
	}
	for _, peer := range st.Peer {
		if peer.ShareeNode || peer.DNSName == "" {
			continue
		}
		out.Peers = append(out.Peers, TailnetPeer{
			Name:    shortName(peer.DNSName, suffix),
			DNSName: strings.TrimSuffix(peer.DNSName, "."),
			OS:      peer.OS,
			Online:  peer.Online,
		})
	}
	sort.Slice(out.Peers, func(i, j int) bool { return out.Peers[i].Name < out.Peers[j].Name })
	return out
}

// shortName turns "host.tailnet.ts.net." into "host" when the name is in this
// tailnet, and otherwise only drops the trailing dot.
func shortName(dnsName, suffix string) string {
	name := strings.TrimSuffix(dnsName, ".")
	if suffix == "" {
		return name
	}
	return strings.TrimSuffix(name, "."+suffix)
}

// Login asks the control server for a new sign-in page. Status then carries
// its address in AuthURL. Start does this by itself for a node that has never
// signed in; Login is for a node whose key has expired.
func (t *Tailnet) Login(ctx context.Context) error {
	srv, err := t.server()
	if err != nil {
		return err
	}
	lc, err := srv.LocalClient()
	if err != nil {
		return err
	}
	return lc.StartLoginInteractive(ctx)
}

// Logout signs the node out and removes its key from the tailnet.
func (t *Tailnet) Logout(ctx context.Context) error {
	srv, err := t.server()
	if err != nil {
		return err
	}
	lc, err := srv.LocalClient()
	if err != nil {
		return err
	}
	return lc.Logout(ctx)
}

// Rebind makes the node reopen its UDP sockets and nothing more. NetworkChanged
// is what the app calls on its return to the foreground; this stays for
// trying the step alone.
func (t *Tailnet) Rebind(ctx context.Context) error {
	srv, err := t.server()
	if err != nil {
		return err
	}
	lc, err := srv.LocalClient()
	if err != nil {
		return err
	}
	return lc.DebugAction(ctx, "rebind")
}

// NetworkChange is what NetworkChanged found, in the form the C API returns it.
type NetworkChange struct {
	// InterfaceBefore and InterfaceAfter are the node's own idea of the
	// interface that carries the default route, before and after the call.
	InterfaceBefore string `json:"interfaceBefore,omitempty"`
	InterfaceAfter  string `json:"interfaceAfter,omitempty"`
	Error           string `json:"error,omitempty"`
}

// How long NetworkChanged waits for the node to take in a new interface.
const networkChangeWait = time.Second

// NetworkChanged tells the node that the device's network may have changed,
// and which interface now carries the default route ("" if unknown). The app
// calls it when the system reports a new network path and when it returns to
// the foreground: tsnet does not learn of either by itself on iOS
// (docs/ARCHITECTURE.md, section 4.3).
//
// The node re-reads the interfaces, reopens its UDP sockets, drops relay
// connections made from addresses it no longer has, and looks for its
// endpoints again. Spike S1 showed that reopening the sockets alone is not
// enough after a change from Wi-Fi to cellular.
func (t *Tailnet) NetworkChanged(ctx context.Context, interfaceName string) (NetworkChange, error) {
	var change NetworkChange
	srv, err := t.server()
	if err != nil {
		return change, err
	}
	lc, err := srv.LocalClient()
	if err != nil {
		return change, err
	}
	monitor, ok := srv.Sys().NetMon.GetOK()
	if !ok {
		return change, errors.New("tailnet node has no network monitor")
	}
	defaultInterface := func() string {
		if state := monitor.InterfaceState(); state != nil {
			return state.DefaultRouteInterface
		}
		return ""
	}
	change.InterfaceBefore = defaultInterface()

	reported := reportDefaultRouteInterface(interfaceName)
	monitor.InjectEvent()
	// The monitor takes the event in on its own goroutine. The rebind below
	// decides which relay connections to drop from the monitor's state, so it
	// must not run before that state shows the new interface.
	if reported && change.InterfaceBefore != interfaceName {
		deadline := time.Now().Add(networkChangeWait)
		for defaultInterface() != interfaceName && time.Now().Before(deadline) && ctx.Err() == nil {
			time.Sleep(10 * time.Millisecond)
		}
	}
	// tsnet's Rebind "should be followed by a call to ReSTUN".
	if err := lc.DebugAction(ctx, "rebind"); err != nil {
		return change, err
	}
	if err := lc.DebugAction(ctx, "restun"); err != nil {
		return change, err
	}
	change.InterfaceAfter = defaultInterface()
	return change, nil
}

// Dial connects to a tailnet host. MagicDNS names, short names included, are
// resolved by the node.
//
// tsnet's own Dial waits for the node to be running until the context ends.
// That suits a node that is still starting, but a node that is waiting for the
// user would only turn into a timeout, so those states fail at once and say why.
func (t *Tailnet) Dial(ctx context.Context, network, address string) (net.Conn, error) {
	srv, err := t.server()
	if err != nil {
		return nil, err
	}
	if lc, err := srv.LocalClient(); err == nil {
		if st, err := lc.StatusWithoutPeers(ctx); err == nil {
			switch st.BackendState {
			case "NeedsLogin":
				return nil, ErrTailnetNeedsLogin
			case "NeedsMachineAuth":
				return nil, ErrTailnetNeedsApproval
			}
		}
	}
	return srv.Dial(ctx, network, address)
}
