// Command cabi is the C API of the OwnTerm bridge. It is built with
// -buildmode=c-archive; see scripts/build-bridge.sh.
//
// Every exported function must be declared in
// Sources/COwnTermBridge/include/ownterm_bridge.h with a matching signature.
// scripts/build-bridge.sh compiles that header against the one cgo generates
// and fails the build if a shared declaration differs.
package main

/*
#include <stdint.h>
#include <stdlib.h>

// Lets an export return `const char *`, which cgo cannot spell directly.
typedef const char ownterm_cstring;
*/
import "C"

import (
	"context"
	"encoding/json"
	"time"
	"unsafe"

	"github.com/wpowiertowski/ownterm.app/Bridge/internal/bridge"
)

var versionCString = (*C.ownterm_cstring)(C.CString(bridge.Version))

//export ownterm_bridge_abi_version
func ownterm_bridge_abi_version() C.int32_t { return C.int32_t(bridge.ABIVersion) }

// The returned string is owned by the bridge and must not be freed.
//
//export ownterm_bridge_version
func ownterm_bridge_version() *C.ownterm_cstring { return versionCString }

//export ownterm_bridge_add
func ownterm_bridge_add(a, b C.int32_t) C.int32_t {
	return C.int32_t(bridge.Add(int32(a), int32(b)))
}

// Spike S1: see the header for the contract of the functions below.

// The process has one tailnet node.
var tailnet bridge.Tailnet

// reply returns v as a JSON document in a C string that the caller frees.
func reply(v any) *C.char {
	data, err := json.Marshal(v)
	if err != nil {
		data, _ = json.Marshal(errorReply{Error: "encoding the reply: " + err.Error()})
	}
	return C.CString(string(data))
}

type errorReply struct {
	Error string `json:"error,omitempty"`
}

func replyError(err error) *C.char {
	if err != nil {
		return reply(errorReply{Error: err.Error()})
	}
	return reply(errorReply{})
}

// How long a call that talks to the node or the control server may take.
const (
	statusTimeout  = 5 * time.Second
	controlTimeout = 15 * time.Second
	maxDialTimeout = 60 * time.Second
)

//export ownterm_bridge_free
func ownterm_bridge_free(s *C.char) { C.free(unsafe.Pointer(s)) }

//export ownterm_tailnet_start
func ownterm_tailnet_start(stateDir, hostname *C.ownterm_cstring) *C.char {
	return replyError(tailnet.Start(C.GoString((*C.char)(stateDir)), C.GoString((*C.char)(hostname))))
}

//export ownterm_tailnet_stop
func ownterm_tailnet_stop() *C.char { return replyError(tailnet.Stop()) }

//export ownterm_tailnet_status
func ownterm_tailnet_status() *C.char {
	ctx, cancel := context.WithTimeout(context.Background(), statusTimeout)
	defer cancel()
	return reply(tailnet.Status(ctx))
}

//export ownterm_tailnet_login
func ownterm_tailnet_login() *C.char {
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	return replyError(tailnet.Login(ctx))
}

//export ownterm_tailnet_logout
func ownterm_tailnet_logout() *C.char {
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	return replyError(tailnet.Logout(ctx))
}

//export ownterm_tailnet_rebind
func ownterm_tailnet_rebind() *C.char {
	ctx, cancel := context.WithTimeout(context.Background(), statusTimeout)
	defer cancel()
	return replyError(tailnet.Rebind(ctx))
}

//export ownterm_tailnet_network_changed
func ownterm_tailnet_network_changed(interfaceName *C.ownterm_cstring) *C.char {
	ctx, cancel := context.WithTimeout(context.Background(), statusTimeout)
	defer cancel()
	change, err := tailnet.NetworkChanged(ctx, C.GoString((*C.char)(interfaceName)))
	if err != nil {
		change.Error = err.Error()
	}
	return reply(change)
}

//export ownterm_ssh_banner
func ownterm_ssh_banner(address *C.ownterm_cstring, viaTailnet, timeoutMillis C.int32_t) *C.char {
	timeout := time.Duration(timeoutMillis) * time.Millisecond
	if timeout <= 0 || timeout > maxDialTimeout {
		timeout = maxDialTimeout
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	dial := bridge.DirectDial
	if viaTailnet != 0 {
		dial = tailnet.Dial
	}
	return reply(bridge.ReadSSHBanner(ctx, dial, C.GoString((*C.char)(address))))
}

func main() {}
