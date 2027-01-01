//go:build !darwin && !ios

package bridge

// reportDefaultRouteInterface does nothing here: on other systems tsnet finds
// the default route itself.
func reportDefaultRouteInterface(string) bool { return false }
