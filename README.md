# ownterm.app
Native SSH client for iPhone and iPad with built-in Tailscale, tmux-backed sessions that reconnect automatically, proper copy/paste, and Apple Passwords AutoFill.

## Documentation

- [Architecture plan](docs/ARCHITECTURE.md)

## Development

Milestone M0 of the [architecture plan](docs/ARCHITECTURE.md#12-milestones) is the
skeleton: a Swift package, the Go bridge, test servers and CI. There is no app target yet.

| Path | Contents |
|---|---|
| `Package.swift`, `Sources/`, `Tests/` | Swift modules, as laid out in section 5 of the plan |
| `Bridge/` | Go module that will hold the Tailscale node and SSH client, built as a C archive |
| `Sources/COwnTermBridge/include/ownterm_bridge.h` | The bridge's C API, written by hand |
| `Tests/Servers/` | Containerised SSH servers for integration tests; see its README |
| `scripts/` | Build and test entry points |

```sh
swift test                  # pure Swift modules; needs only a Swift 6 toolchain
scripts/test.sh             # everything, with the Go bridge linked in; also needs Go and a C compiler
(cd Bridge && go test ./...)
scripts/build-bridge.sh ios # OwnTermBridge.xcframework; needs Xcode
Tests/Servers/up.sh && Tests/Servers/smoke.sh   # needs Docker
```

`scripts/test.sh` is the one to run before a pull request. Plain `swift test` leaves out
`BridgeKit`, because the package links the bridge only when `OWNTERM_BRIDGE_LIB_DIR` is set,
which the script does.

CI runs the Swift, Go and test-server steps on Linux. On macOS it runs the bridge tests and
the iOS xcframework build.
