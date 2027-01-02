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
	"errors"
	"io"
	"sync"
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

// The SSH client: see the header for the contract of the functions below.

// registry gives C a number for each Go object it holds.
type registry[T any] struct {
	mu    sync.Mutex
	last  int64
	items map[int64]T
}

func (r *registry[T]) add(item T) int64 {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.items == nil {
		r.items = make(map[int64]T)
	}
	r.last++
	r.items[r.last] = item
	return r.last
}

func (r *registry[T]) get(id C.int64_t) (T, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	item, ok := r.items[int64(id)]
	return item, ok
}

func (r *registry[T]) remove(id C.int64_t) (T, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	item, ok := r.items[int64(id)]
	delete(r.items, int64(id))
	return item, ok
}

var (
	sshConnections registry[*bridge.SSHConn]
	sshChannels    registry[*bridge.SSHChannel]

	errNoConnection = errors.New("no such SSH connection")
	errNoChannel    = errors.New("no such SSH channel")
)

type idReply struct {
	ID    int64  `json:"id,omitempty"`
	Error string `json:"error,omitempty"`
}

// A call's time limit in milliseconds, or fallback if none is given.
func limit(millis C.int32_t, fallback time.Duration) time.Duration {
	if millis <= 0 {
		return fallback
	}
	return time.Duration(millis) * time.Millisecond
}

//export ownterm_ssh_connect
func ownterm_ssh_connect(request *C.ownterm_cstring) *C.char {
	var parsed struct {
		bridge.SSHRequest
		ViaTailnet bool `json:"viaTailnet"`
	}
	if err := json.Unmarshal([]byte(C.GoString((*C.char)(request))), &parsed); err != nil {
		return reply(idReply{Error: "reading the request: " + err.Error()})
	}
	dial := bridge.DirectDial
	if parsed.ViaTailnet {
		dial = tailnet.Dial
	}
	return reply(idReply{ID: sshConnections.add(bridge.StartSSH(dial, parsed.SSHRequest))})
}

//export ownterm_ssh_next_event
func ownterm_ssh_next_event(connection C.int64_t) *C.char {
	conn, ok := sshConnections.get(connection)
	if !ok {
		return reply(bridge.SSHEvent{Type: bridge.SSHEventClosed})
	}
	return reply(conn.NextEvent())
}

//export ownterm_ssh_reply
func ownterm_ssh_reply(connection C.int64_t, answer *C.ownterm_cstring) *C.char {
	conn, ok := sshConnections.get(connection)
	if !ok {
		return replyError(errNoConnection)
	}
	var parsed bridge.SSHReply
	if err := json.Unmarshal([]byte(C.GoString((*C.char)(answer))), &parsed); err != nil {
		return replyError(errors.New("reading the reply: " + err.Error()))
	}
	return replyError(conn.Reply(parsed))
}

//export ownterm_ssh_run
func ownterm_ssh_run(connection C.int64_t, command *C.ownterm_cstring, timeoutMillis, maxBytes C.int32_t) *C.char {
	conn, ok := sshConnections.get(connection)
	if !ok {
		return replyError(errNoConnection)
	}
	ctx, cancel := context.WithTimeout(context.Background(), limit(timeoutMillis, controlTimeout))
	defer cancel()
	size := int(maxBytes)
	if size <= 0 {
		size = 1 << 20
	}
	return reply(conn.Run(ctx, C.GoString((*C.char)(command)), size))
}

//export ownterm_ssh_ping
func ownterm_ssh_ping(connection C.int64_t, timeoutMillis C.int32_t) *C.char {
	conn, ok := sshConnections.get(connection)
	if !ok {
		return replyError(errNoConnection)
	}
	ctx, cancel := context.WithTimeout(context.Background(), limit(timeoutMillis, statusTimeout))
	defer cancel()
	return replyError(conn.Ping(ctx))
}

//export ownterm_ssh_close
func ownterm_ssh_close(connection C.int64_t) {
	if conn, ok := sshConnections.remove(connection); ok {
		conn.Close()
	}
}

//export ownterm_ssh_channel_open
func ownterm_ssh_channel_open(connection C.int64_t, request *C.ownterm_cstring) *C.char {
	conn, ok := sshConnections.get(connection)
	if !ok {
		return reply(idReply{Error: errNoConnection.Error()})
	}
	var parsed bridge.SSHChannelRequest
	if err := json.Unmarshal([]byte(C.GoString((*C.char)(request))), &parsed); err != nil {
		return reply(idReply{Error: "reading the request: " + err.Error()})
	}
	channel, err := conn.Open(parsed)
	if err != nil {
		return reply(idReply{Error: err.Error()})
	}
	return reply(idReply{ID: sshChannels.add(channel)})
}

//export ownterm_ssh_channel_read
func ownterm_ssh_channel_read(channel C.int64_t, stream C.int32_t, buffer unsafe.Pointer, capacity C.int32_t) C.int32_t {
	ch, ok := sshChannels.get(channel)
	if !ok || buffer == nil || capacity <= 0 {
		return -1
	}
	// Reads straight into the caller's memory: output is not copied on this side.
	n, err := ch.Read(int(stream), unsafe.Slice((*byte)(buffer), int(capacity)))
	switch {
	case n > 0:
		return C.int32_t(n)
	case err == nil || errors.Is(err, io.EOF):
		return 0
	default:
		return -1
	}
}

//export ownterm_ssh_channel_write
func ownterm_ssh_channel_write(channel C.int64_t, bytes unsafe.Pointer, count C.int32_t) *C.char {
	ch, ok := sshChannels.get(channel)
	if !ok {
		return replyError(errNoChannel)
	}
	if bytes == nil || count <= 0 {
		return replyError(nil)
	}
	return replyError(ch.Write(C.GoBytes(bytes, C.int(count))))
}

//export ownterm_ssh_channel_close_input
func ownterm_ssh_channel_close_input(channel C.int64_t) *C.char {
	ch, ok := sshChannels.get(channel)
	if !ok {
		return replyError(errNoChannel)
	}
	return replyError(ch.CloseInput())
}

//export ownterm_ssh_channel_resize
func ownterm_ssh_channel_resize(channel C.int64_t, columns, rows C.int32_t) *C.char {
	ch, ok := sshChannels.get(channel)
	if !ok {
		return replyError(errNoChannel)
	}
	return replyError(ch.Resize(int(columns), int(rows)))
}

//export ownterm_ssh_channel_wait
func ownterm_ssh_channel_wait(channel C.int64_t, timeoutMillis C.int32_t) *C.char {
	ch, ok := sshChannels.get(channel)
	if !ok {
		return reply(bridge.SSHChannelStatus{Error: errNoChannel.Error()})
	}
	ctx, cancel := context.WithTimeout(context.Background(), limit(timeoutMillis, statusTimeout))
	defer cancel()
	return reply(ch.Wait(ctx))
}

//export ownterm_ssh_channel_close
func ownterm_ssh_channel_close(channel C.int64_t) {
	if ch, ok := sshChannels.remove(channel); ok {
		ch.Close()
	}
}

//export ownterm_ssh_generate_key
func ownterm_ssh_generate_key(comment *C.ownterm_cstring) *C.char {
	return reply(bridge.GenerateSSHKey(C.GoString((*C.char)(comment))))
}

func main() {}
