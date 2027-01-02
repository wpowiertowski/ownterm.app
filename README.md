# ownterm.app
Native SSH client for iPhone and iPad with built-in Tailscale, tmux-backed sessions that reconnect automatically, proper copy/paste, and Apple Passwords AutoFill.

## Documentation

- [Architecture plan](docs/ARCHITECTURE.md)
- [Building and distributing](docs/RELEASING.md): running on a device, Xcode Cloud, TestFlight
- [Running the device spikes](docs/SPIKES.md): the checks that need a physical iPhone

## Development

Milestone M0 of the [architecture plan](docs/ARCHITECTURE.md#12-milestones) is the
skeleton: a Swift package, the Go bridge, test servers and CI. Milestone M1 adds the app
target. So far it shows that it reaches the Go bridge and carries the screens for the
device spikes, among them an embedded Tailscale node.

| Path | Contents |
|---|---|
| `Package.swift`, `Sources/`, `Tests/` | Swift modules, as laid out in section 5 of the plan |
| `project.yml`, `OwnTerm.xcodeproj`, `OwnTermApp/` | The iOS app target. The project is generated from `project.yml` by XcodeGen and committed |
| `Design/` | Source artwork, such as the app icon's SVG master |
| `Bridge/` | Go module that will hold the Tailscale node and SSH client, built as a C archive |
| `Sources/COwnTermBridge/include/ownterm_bridge.h` | The bridge's C API, written by hand |
| `Tests/Servers/` | Containerised SSH servers for integration tests; see its README |
| `scripts/` | Build and test entry points |
| `ci_scripts/` | Scripts that Xcode Cloud runs; see [docs/RELEASING.md](docs/RELEASING.md) |

```sh
swift test                  # pure Swift modules; needs only a Swift 6 toolchain
scripts/test.sh             # everything, with the Go bridge linked in; also needs Go and a C compiler
(cd Bridge && go test ./...)
scripts/build-bridge.sh ios # OwnTermBridge.xcframework; needs Xcode. Run before building the app
scripts/generate-project.sh # OwnTerm.xcodeproj from project.yml; needs the pinned XcodeGen
Tests/Servers/up.sh && Tests/Servers/smoke.sh   # needs Docker
```

`scripts/test.sh` is the one to run before a pull request. Plain `swift test` leaves out
`BridgeKit`, because the package links the bridge only when `OWNTERM_BRIDGE_LIB_DIR` is set,
which the script does.

To run the app, build the bridge once with `scripts/build-bridge.sh ios`, then open
`OwnTerm.xcodeproj` and run the `OwnTerm` scheme. The app links
`Bridge/build/OwnTermBridge.xcframework`, which is not committed; rebuild it whenever
`Bridge/` changes.

CI runs the Swift, Go and test-server steps on Linux. On macOS it runs the bridge tests and
the iOS xcframework build, checks that the committed Xcode project matches `project.yml`,
and builds the app for the simulator. A pull request that changes only documentation
(Markdown files, `docs/`, `LICENSE`) starts no CI run, so it shows no checks.

The macOS steps run on GitHub's runners unless the repository variable `MAC_RUNNER` names
the owner's self-hosted Mac. Then the repository's own runs use that Mac, and a fork's pull
request still uses GitHub's runners. The comment on the `route` job in
`.github/workflows/ci.yml` says what protects the Mac and how to switch back.
