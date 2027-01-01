// Package bridge holds the logic behind the C API in ../../cabi.
//
// It will host the tsnet node and the SSH client (docs/ARCHITECTURE.md,
// sections 4.2 and 4.3). It holds no policy: decisions about host keys,
// credentials and reconnects are made in Swift.
package bridge

// ABIVersion changes whenever the C API in ownterm_bridge.h changes
// incompatibly. Swift checks it at start-up.
const ABIVersion = 1

// Version is the bridge's own version string.
const Version = "0.0.1"

// Add exists to prove the Swift to Go call path in milestone M0.
func Add(a, b int32) int32 { return a + b }
