// Command cabi is the C API of the OwnTerm bridge. It is built with
// -buildmode=c-archive; see scripts/build-bridge.sh.
//
// Every exported function must be declared in
// Sources/COwnTermBridge/include/ownterm_bridge.h with a matching signature.
package main

/*
#include <stdint.h>
*/
import "C"

import "github.com/wpowiertowski/ownterm.app/Bridge/internal/bridge"

var versionCString = C.CString(bridge.Version)

//export ownterm_bridge_abi_version
func ownterm_bridge_abi_version() C.int32_t { return C.int32_t(bridge.ABIVersion) }

// The returned string is owned by the bridge and must not be freed.
//
//export ownterm_bridge_version
func ownterm_bridge_version() *C.char { return versionCString }

//export ownterm_bridge_add
func ownterm_bridge_add(a, b C.int32_t) C.int32_t {
	return C.int32_t(bridge.Add(int32(a), int32(b)))
}

func main() {}
