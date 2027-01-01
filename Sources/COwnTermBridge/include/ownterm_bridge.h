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

#ifdef __cplusplus
}
#endif

#endif
