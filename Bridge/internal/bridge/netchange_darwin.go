//go:build darwin || ios

package bridge

import "tailscale.com/net/netmon"

// reportDefaultRouteInterface passes the interface that the system's path
// monitor chose on to tsnet. On Apple systems tsnet relies on the app for
// this: it is what its own apps do from NWPathMonitor. It reports whether the
// node can use the name.
func reportDefaultRouteInterface(name string) bool {
	if name == "" {
		return false
	}
	netmon.UpdateLastKnownDefaultRouteInterface(name)
	return true
}
