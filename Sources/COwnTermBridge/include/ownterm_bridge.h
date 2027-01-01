// C API of the OwnTerm Go bridge. Implemented in Bridge/cabi/main.go.
// Keep the two files in step, and bump ABIVersion in Go on incompatible changes.
#ifndef OWNTERM_BRIDGE_H
#define OWNTERM_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// ABI version this header describes.
#define OWNTERM_BRIDGE_ABI_VERSION 1

/// ABI version of the linked bridge. Must equal OWNTERM_BRIDGE_ABI_VERSION.
int32_t ownterm_bridge_abi_version(void);

/// Bridge version string. Owned by the bridge; do not free.
const char *ownterm_bridge_version(void);

/// Returns a + b. Exists to prove the call path.
int32_t ownterm_bridge_add(int32_t a, int32_t b);

// Spike S1 (docs/ARCHITECTURE.md, Appendix A): the embedded Tailscale node and a dial that
// reads a server's SSH banner. This part of the API is provisional. It is replaced once
// the spike's results are in.
//
// Each function below blocks until it has a result, and returns a JSON document in a
// string that the caller must release with ownterm_bridge_free. A document with a
// non-empty "error" member reports failure. The functions are safe to call from any
// thread, and concurrently.

/// Releases a string returned by the bridge. NULL is allowed.
void ownterm_bridge_free(char *string);

/// Starts the tailnet node with its state in state_dir. Returns once the node is
/// initialised; ownterm_tailnet_status says whether a sign-in is needed.
char *ownterm_tailnet_start(const char *state_dir, const char *hostname);

/// Stops the node. Its state stays on disk.
char *ownterm_tailnet_stop(void);

/// Node status: started, state, authURL, tailnet, selfName, ips, keyExpiry, health, peers.
char *ownterm_tailnet_status(void);

/// Asks the control server for a new sign-in page; the status then carries its address.
char *ownterm_tailnet_login(void);

/// Signs the node out of the tailnet.
char *ownterm_tailnet_logout(void);

/// Makes the node reopen its sockets. Called when the app returns to the foreground.
char *ownterm_tailnet_rebind(void);

/// Connects to address ("host" or "host:port", port 22 by default), through the tailnet
/// node if via_tailnet is non-zero, and reads the SSH identification line.
/// Returns banner, error, dialMillis and totalMillis.
char *ownterm_ssh_banner(const char *address, int32_t via_tailnet, int32_t timeout_ms);

#ifdef __cplusplus
}
#endif

#endif
