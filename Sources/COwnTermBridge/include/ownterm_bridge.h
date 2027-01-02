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

/// Makes the node reopen its sockets and nothing more.
char *ownterm_tailnet_rebind(void);

/// Tells the node that the device's network may have changed: it re-reads the interfaces,
/// reopens its sockets and looks for its endpoints again. interface_name is the interface
/// that now carries the default route, as the system's path monitor names it, or "" if
/// unknown. Called on every new network path and when the app returns to the foreground.
/// Returns interfaceBefore, interfaceAfter and error.
char *ownterm_tailnet_network_changed(const char *interface_name);

/// Connects to address ("host" or "host:port", port 22 by default), through the tailnet
/// node if via_tailnet is non-zero, and reads the SSH identification line.
/// Returns banner, error, dialMillis and totalMillis.
char *ownterm_ssh_banner(const char *address, int32_t via_tailnet, int32_t timeout_ms);

// The SSH client (docs/ARCHITECTURE.md, section 4.2).
//
// A connection is a conversation. ownterm_ssh_connect starts it and returns at once. The
// caller then reads events with ownterm_ssh_next_event, on a thread of its own. An event
// is a JSON document with a "type":
//
//   hostKey      a question: address, keyType, key (base64 of the SSH wire format) and
//                fingerprint. Answer {"accept": true} to go on.
//   publicKeys   a question: which private keys to offer. Answer
//                {"keys": [{"pem": "...", "passphrase": "..."}]}, or no keys.
//   password     a question, with attempt counting from 1. Answer {"password": "..."}.
//   interactive  a question: name, instruction and prompts [{"text", "echo"}]. Answer
//                {"answers": [...]}, one for each prompt.
//   banner       message: text the server sent before authentication.
//   connected    serverVersion. Channels can be opened from now on.
//   failed       reason and error: the connection was never established.
//   disconnected reason and error: an established connection ended.
//   closed       there are no more events.
//
// A question is answered with ownterm_ssh_reply. {"cancel": true} abandons the attempt,
// whatever the question. The handshake's time limit does not run while a question waits.
// Reasons: unreachable, timeout, hostKeyRejected, authentication, cancelled, closed,
// protocol, connectionLost.
//
// The bridge decides nothing: it trusts no host key and keeps no credential.

/// Starts a connection. request is {"address": "host" or "host:port", "user",
/// "viaTailnet", "handshakeTimeoutMillis", "hostKeyAlgorithms": [...]}; only address and
/// user are required. Returns {"id"} or {"error"}. Every connection must be released with
/// ownterm_ssh_close.
char *ownterm_ssh_connect(const char *request);

/// Blocks until the conversation's next event and returns it.
char *ownterm_ssh_next_event(int64_t connection);

/// Answers the pending question.
char *ownterm_ssh_reply(int64_t connection, const char *answer);

/// Runs a command with no terminal and collects its output: output and errorOutput
/// (base64), truncated, exited, exitStatus, signal, error. Each stream is cut at max_bytes
/// (1 MiB if 0). Gives up after timeout_ms (15 s if 0).
char *ownterm_ssh_run(int64_t connection, const char *command, int32_t timeout_ms, int32_t max_bytes);

/// Asks the server for a sign of life. An error means none came within timeout_ms.
char *ownterm_ssh_ping(int64_t connection, int32_t timeout_ms);

/// Closes the connection and releases it. Its channels still have to be closed.
void ownterm_ssh_close(int64_t connection);

/// Starts a program on a new channel. request is {"command", "pty": {"term", "columns",
/// "rows"}}: no command means a login shell, and pty gives the program a terminal.
/// Returns {"id"} or {"error"}. Every channel must be released with
/// ownterm_ssh_channel_close, and both of its streams must be read to their end.
char *ownterm_ssh_channel_open(int64_t connection, const char *request);

/// Blocks until the stream has data and copies up to capacity bytes into buffer. stream is
/// 0 for output and 1 for error output. Returns the number of bytes, 0 at the end of the
/// stream, or -1 on an error.
int32_t ownterm_ssh_channel_read(int64_t channel, int32_t stream, void *buffer, int32_t capacity);

/// Sends count bytes to the program's input. The bytes are not changed.
char *ownterm_ssh_channel_write(int64_t channel, void *bytes, int32_t count);

/// Tells the program that its input has ended.
char *ownterm_ssh_channel_close_input(int64_t channel);

/// Tells the program's terminal its new size.
char *ownterm_ssh_channel_resize(int64_t channel, int32_t columns, int32_t rows);

/// Waits up to timeout_ms (5 s if 0) for the program to end. Returns exited, exitStatus,
/// signal and error; exited is false if the program still runs.
char *ownterm_ssh_channel_wait(int64_t channel, int32_t timeout_ms);

/// Closes the channel and releases it.
void ownterm_ssh_channel_close(int64_t channel);

/// Makes an Ed25519 key pair: pem (the private key in OpenSSH format, no passphrase),
/// authorizedKey (the line for a server's authorized_keys, ending in comment) and
/// fingerprint. For the M1 test screen; the app makes its own keys from milestone M4.
char *ownterm_ssh_generate_key(const char *comment);

#ifdef __cplusplus
}
#endif

#endif
