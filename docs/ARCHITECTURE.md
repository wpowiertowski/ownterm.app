# OwnTerm architecture plan

Status: milestone M0 is complete and M1 has started. The repository holds the module
skeleton, the Go bridge's call path, an app target that reaches it, test servers and CI.
No feature is implemented yet.
Last updated: 2027-01-01.

OwnTerm is a native SSH client for iPhone and iPad. This document records what
it is for, the technical decisions behind it, how the code will be organised,
and the order in which it will be built.

## Summary

The stack, with every choice approved by the project owner (section 13):

| Area | Choice |
|---|---|
| UI | SwiftUI app; UIKit terminal view |
| Terminal engine | SwiftTerm (MIT), behind a `TerminalEngine` protocol |
| SSH | Go `golang.org/x/crypto/ssh` (BSD-3-Clause) |
| Tailscale | `tsnet` (BSD-3-Clause) in the same Go archive as SSH, exposed to Swift through a small C API owned by this project |
| tmux | Control mode on tmux 3.2 or later; plain tmux in a PTY on older tmux; plain shell with a warning when tmux is absent. On opening a host the app lists its tmux sessions to attach to, or creates one with a typed or generated name |
| Passwords | Native secure-field sheet, filled by the user through the system AutoFill key; optional save to the app's Keychain. The app cannot read from or write to Apple Passwords. |
| Keys | Ed25519 synced through iCloud Keychain by default; Secure Enclave P-256 as the "this device only" choice; imported RSA and ECDSA |
| Storage and sync | iCloud sync in v1: iCloud Keychain for keys, passwords and known hosts; local JSON files mirrored to the user's private CloudKit database for hosts, settings and session records. Tailscale node state stays on each device. |
| Resume on another device | A "Continue" list built from synced session records, plus Handoff; the second device attaches to the same tmux session |
| Availability | Countries that add requirements beyond the standard process are excluded, starting with France |
| Minimum OS | iOS 27.0 and iPadOS 27.0 |

What is proven and what is not:

- **tested:** tmux control mode delivers full scrollback with wrapped lines
  intact, and plain mode does not (spike S2, byte-level, tmux 3.4 on Linux).
- **verified** from current sources: library features, licences and
  maintenance; what AutoFill and the Keychain allow; tsnet's login, state
  store and MagicDNS behaviour.
- **not proven:** everything that needs a physical device. That is the
  embedded Tailscale node surviving suspend and resume, its memory and size,
  touch selection quality in SwiftTerm, the exact AutoFill interaction, and
  iCloud sync timing between two devices. Milestones M1 and M2 exist to
  settle these before anything else is built.

The three largest risks are listed in [section 13](#13-risks-and-open-questions).

## How to read this document

Every key claim carries one of three labels:

| Label | Meaning |
|---|---|
| **verified** | Checked against a current primary source on the date above. The link follows the claim. |
| **tested** | Observed in a spike run for this plan. The spike and its limits are described in [Appendix A](#appendix-a-spikes). |
| **assumption** | Not checked, or cannot be checked without hardware this plan did not have. Treat as a risk until a spike replaces it. |

A claim with no label is a design choice, not a statement of fact.

## Contents

[Summary](#summary)

1. [Goals](#1-goals)
2. [Constraints](#2-constraints)
3. [Assumptions](#3-assumptions)
4. [Technical decisions](#4-technical-decisions)
5. [Module structure](#5-module-structure)
6. [Key protocols](#6-key-protocols)
7. [Connection state machine](#7-connection-state-machine)
8. [Data flow](#8-data-flow)
9. [Security model](#9-security-model)
10. [Testing strategy](#10-testing-strategy)
11. [v1 scope](#11-v1-scope)
12. [Milestones](#12-milestones)
13. [Risks and open questions](#13-risks-and-open-questions)

[Appendix A: Spikes](#appendix-a-spikes)

## 1. Goals

In priority order. When two goals conflict, the higher one wins.

1. **Persistent sessions.** A session lives in tmux on the server, not in the
   app. When the app returns to the foreground it reconnects and reattaches
   without the user doing anything. Hosts, keys and known host keys sync
   through the user's iCloud, so a session started on iPhone can be resumed
   on iPad.
2. **Excellent copy and paste.** Selection feels native and extends across
   scrollback. Wrapped lines copy as one line. Bracketed paste, OSC 52 and
   hardware keyboard shortcuts work.
3. **Built-in Tailscale.** The app reaches tailnet hosts through an embedded
   userspace node. The Tailscale app and a VPN extension are not needed.
4. **Apple Passwords support.** SSH passwords are filled by system AutoFill.
   Saving to the app's own Keychain is optional.

### What "done" means for each goal

| Goal | Observable result |
|---|---|
| Persistent sessions | After the app has been suspended for an hour and the network has changed, bringing it to the foreground shows the same tmux session, with no user input, within a few seconds on a good network. |
| Resume on another device | With a tmux session open on iPhone, the user opens OwnTerm on an iPad signed in to the same Apple Account, taps the session under "Continue", and is attached to the same tmux session with its scrollback, without re-entering the host, importing a key or approving a host key. |
| Copy and paste | A user selects text that starts in scrollback and ends on the visible screen, copies it, and pastes it elsewhere with the original line breaks: none added at wrap points, none lost at real newlines. |
| Built-in Tailscale | On a device with no Tailscale app installed and no VPN profile, the user signs in once and connects to a tailnet host by its MagicDNS name. |
| Apple Passwords | At a password prompt the user fills a saved password with Face ID and two or three taps, without leaving the app. |

## 2. Constraints

| # | Constraint | Consequence for the design |
|---|---|---|
| C1 | Swift and SwiftUI, with UIKit or Metal where the terminal needs it. | The terminal surface is a UIKit view wrapped for SwiftUI. Everything else is SwiftUI. |
| C2 | iOS suspends backgrounded apps. No reliance on holding a socket open, and no misuse of background modes. | The app treats every return to the foreground as a possible reconnect. Session state that must survive lives on the server. |
| C3 | Apps cannot browse or read Apple Passwords entries. | Password entry is a native secure field that the user fills through AutoFill. The app never enumerates credentials. |
| C4 | Must pass App Store review. Every dependency licence must allow App Store distribution. | No GPL or LGPL code is linked into the app. Licences are checked per dependency in section 4. |
| C5 | No backend and no OwnTerm account. | All state is on the device or in the user's own iCloud. Sync uses only Apple's iCloud services under the user's Apple Account. Tailscale sign-in goes straight to the user's tailnet. |
| C6 | Solo developer. | Prefer maintained libraries, a small v1, and few languages and build systems. |

## 3. Assumptions

These were not asked as questions because a reasonable default exists. If one
is wrong, the section it affects is named so the impact is easy to find.

| # | Assumption | Affects |
|---|---|---|
| A1 | The app is open source under the MIT licence, as the repository's `LICENSE` file says. Confirmed by the project owner. Dependencies must be compatible with that as well as with the App Store. | Dependency choices |
| A2 | v1 ships on the App Store for iPhone and iPad only. Mac Catalyst and visionOS are not targets. | Minimum OS, UI structure |
| A3 | The user controls the servers they connect to and can install tmux on them. Hosts without tmux must still work, with no persistence. | tmux integration |
| A4 | Tailnets use Tailscale's hosted control plane. A custom control URL (Headscale) is a setting that costs little to add but is not tested in v1. | Tailscale embedding |
| A5 | The developer has a Mac with current Xcode, a physical iPhone and iPad, an Apple Developer Program membership, and a tailnet with at least one Linux host. Device spikes need all of these. | Spikes, milestones |
| A6 | The developer controls the `ownterm.app` domain and can serve an `apple-app-site-association` file from it if needed. | Password flow |
| A7 | The app collects no analytics and makes no network connections other than those the user configures, plus Tailscale's control and relay servers when Tailscale is enabled. | Security model, privacy label |
| A8 | The business model is undecided and does not shape the architecture. | None |
| A10 | For sync, the user's devices are signed in to the same Apple Account with iCloud Keychain turned on. Without that the app works fully on one device and does not sync. | Storage and sync |
| A11 | Any country or region whose rules add requirements beyond the standard App Store process is left out of the release, as the project owner decided. | Compliance, release |
| A9 | Mosh, SFTP, port forwarding UI, and snippets or automation are not needed for v1. | v1 scope |

## 4. Technical decisions

Each decision compares options, recommends one, and gives reasons, risks and
a fallback. Rows marked "decided" were approved by the project owner; the
fallbacks still apply if a milestone disproves the choice. Sources were read on 2027-01-01, mostly from the projects' own
source trees and Apple's developer documentation.

Research limits: `tailscale.com` documentation, Apple's support site and the
Apple Developer Forums could not be read from the environment this plan was
written in. Facts that depend on them are marked **assumption**, even where
they are widely repeated.

| # | Decision | Recommendation | Fallback |
|---|---|---|---|
| 4.1 | Terminal engine | SwiftTerm | libghostty-vt with an own renderer |
| 4.2 | SSH library | Go `x/crypto/ssh`, inside the Go bridge (decided) | libssh2 |
| 4.3 | Tailscale embedding | Own thin Go bridge over `tsnet` (decided) | `libtailscale` as shipped |
| 4.4 | tmux integration | Control mode, with plain mode as automatic fallback (decided) | Plain mode only |
| 4.5 | Password flow | Native secure field, filled by the user through the AutoFill key; optional save to the app's Keychain | Same, without AutoFill guidance |
| 4.6 | Storage and sync | iCloud sync in v1 (decided): iCloud Keychain for keys, passwords and known hosts; CloudKit for hosts and session records | `NSUbiquitousKeyValueStore` for hosts |
| 4.7 | Minimum iOS | iOS 27.0 (decided) | iOS 26 |

### 4.1 Terminal engine

| | SwiftTerm | libghostty-vt | Web terminal (hterm or xterm.js in `WKWebView`) |
|---|---|---|---|
| Licence | MIT | MIT | BSD-3 / MIT |
| Latest | v1.99.8, 31 Dec 2026; commits daily | `vt-1.1.0`, 10 Dec 2026; C ABI stable since `vt-1.0.0` (Nov 2026) | active |
| What you get on iOS | VT engine, UIKit `TerminalView`, SwiftUI wrapper, CoreGraphics renderer, optional Metal renderer | VT engine only. iOS is a tier 1 target with a prebuilt xcframework. No renderer, no view. Ghostty's own Metal renderer does not build for iOS. | Engine and renderer in JavaScript |
| Selection | Built in: long-press and drag recognisers, `UITextInput` selection rects. Edit menu still uses deprecated `UIMenuController`. | Selection model and gesture API in C; all UIKit work is yours | Web selection, not native |
| Wrapped lines | `BufferLine.isWrapped`; copy joins soft-wrapped rows | Row wrap flags; formatter with an unwrap option | yes |
| OSC 52, bracketed paste, Kitty keyboard | all present | all present | varies |
| Scrollback | yes | yes, compressed | yes |
| Hardware keyboard | `pressesBegan` handling in the view | Key encoder in C; UIKit handling is yours | via web view |
| Work to reach a usable terminal | Small: embed the view, then fix what falls short | Large: renderer, fonts, view, gestures, accessibility | Medium, but native feel is hard |

All rows are **verified** from source on 2027-01-01:
[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm),
[Ghostty `PACKAGING-LIBGHOSTTY.md`](https://github.com/ghostty-org/ghostty/blob/main/PACKAGING-LIBGHOSTTY.md),
[Ghostty `include/ghostty/vt/`](https://github.com/ghostty-org/ghostty/tree/main/include/ghostty),
[Ghostty `Config.zig`](https://github.com/ghostty-org/ghostty/blob/main/src/build/Config.zig).
SwiftTerm's README lists Secure ShellFish and La Terminal as shipping users.

**Recommendation: SwiftTerm.**

Reasons:

- It is the only option that provides a working iOS terminal view today. For
  a solo developer that is months of work not spent on a renderer.
- The two properties goal 2 depends on, a per-line wrap flag and copy that
  joins wrapped rows, exist and are public.
- MIT licence, same as the app.

Risks:

- iOS selection is the less polished part of SwiftTerm (its README describes
  the selection engine as macOS-first, **verified**). Expect to replace the
  edit menu with `UIEditMenuInteraction` and tune gestures, either upstream or
  in a subclass. The size of that work is an **assumption** until milestone
  M2.
- Rendering speed with the Metal path on older iPhones is an **assumption**.

Fallback: libghostty-vt with an own Metal and CoreText renderer. The
`TerminalEngine` protocol in section 6 keeps the rest of the app independent
of the engine, so this swap is contained in one module. It is also the likely
long-term direction if SwiftTerm's selection cannot be made good enough. The
web terminal is rejected because selection and keyboard handling would not
feel native.

### 4.2 SSH library

| | Go `x/crypto/ssh` | swift-nio-ssh (with or without Citadel) | libssh2 | libssh |
|---|---|---|---|---|
| Licence | BSD-3-Clause | Apache-2.0 (Citadel: MIT) | BSD-3-Clause | LGPL-2.1 |
| Latest | v0.62.0, commits Dec 2026 | 0.15.5, 16 Dec 2026; still 0.x | 1.11.1, Oct 2024; master active | 0.12.2 |
| Ed25519, ECDSA | yes | yes | yes | yes |
| RSA with `rsa-sha2-256/512` | yes | no RSA; Citadel adds SHA-1 `ssh-rsa` only | yes | yes |
| Keyboard-interactive | yes | no (issue #136 open since 2023) | yes | yes |
| `none` auth (Tailscale SSH) | tried first automatically | explicit `.none` | via `userauth_list` | yes |
| Host key hook | `HostKeyCallback`, `knownhosts` package | `validateHostKey` delegate, no parser | `libssh2_knownhost_*` | yes |
| Jump hosts | `Client.Dial` + `NewClientConn` on any `net.Conn` | `directTCPIP` channels, hand-built | `direct_tcpip` | yes |
| Secure Enclave key | `Signer` interface, can call back to Swift | built in (`secureEnclaveP256Key:`) | sign callback | callback |
| Runs over a tsnet connection | directly, same process and language | needs an fd or loopback bridge | fd or send/recv callbacks | fd |
| Extra build burden | none beyond the Go archive already needed for Tailscale | none | OpenSSL or mbedTLS xcframework | same, plus LGPL relinking duty |

All rows are **verified** from each project's source tree on 2027-01-01:
[golang/crypto `ssh/`](https://github.com/golang/crypto/tree/master/ssh),
[swift-nio-ssh](https://github.com/apple/swift-nio-ssh) and its
[issue #136](https://github.com/apple/swift-nio-ssh/issues/136),
[Citadel](https://github.com/orlandos-nl/Citadel),
[libssh2](https://github.com/libssh2/libssh2),
[libssh mirror](https://github.com/libssh/libssh-mirror).

**Decided: Go `golang.org/x/crypto/ssh`, compiled into the same Go
archive as the Tailscale node (section 4.3).**

Reasons:

- It is the only option that covers every requirement without patches:
  modern RSA signatures, keyboard-interactive (needed for PAM and 2FA
  servers), known-hosts handling, certificates, jump hosts, and `none` auth
  for Tailscale SSH.
- The Go runtime is already in the binary for Tailscale. SSH adds little size
  and no new toolchain.
- An SSH connection runs directly on the `net.Conn` that tsnet returns. No
  file descriptor bridge and no loopback proxy, which also avoids an open iOS
  bug with tsnet's loopback listener (section 4.3).
- Jump hosts are a few lines: dial the target through the first client, then
  start a second client on that connection.

How each required feature is covered:

| Feature | Approach |
|---|---|
| Key types | Ed25519 and ECDSA P-256 generated in the app; RSA, ECDSA P-384/521 and Ed25519 accepted on import in OpenSSH format. |
| Secure Enclave | A Go `Signer` whose `Sign` calls a Swift callback. Swift signs with `SecureEnclave.P256.Signing.PrivateKey`. The public key type is `ecdsa-sha2-nistp256`. |
| Keyboard-interactive | The Go challenge callback forwards prompts to Swift. Swift shows a native sheet, with a secure field when echo is off. |
| Host key verification | The Go `HostKeyCallback` forwards the key and fingerprint to Swift and blocks until Swift answers. The known-hosts store lives in Swift (section 4.6). Trust on first use with an explicit prompt; a changed key is a hard stop. A server usually has several host keys. For a host with no stored key the bridge asks for Ed25519 first, then ECDSA, then RSA, as OpenSSH does. For a host with a stored key the app asks for that key's type, so that the server presents the stored key and not another one that would look like a changed key. |
| Jump hosts | One hop in v1, configured per host (`ProxyJump` equivalent). Each hop's host key is verified separately. |
| Tailscale SSH | `none` auth succeeds with no credentials. Check mode sends its URL as an SSH auth banner and holds authentication open ([tailssh.go](https://github.com/tailscale/tailscale/blob/main/ssh/tailssh/tailssh.go), **verified**), so the bridge surfaces `BannerCallback` text to Swift and does not time out the auth phase while a banner URL is showing. |

Risks:

- Every byte of terminal output crosses the Go to Swift boundary. On a Mac,
  50 MB from a container's `sshd` reach Swift at about 600 MB/s, in pieces
  of up to 64 KB: **verified** by test. The rate on an iPhone is still to be
  measured in milestone M1; the criterion there is 10 MB/s.
- The bridge API is custom code that only this project maintains. It is kept
  narrow: connect, authenticate callbacks, open PTY, write, resize, close.
- `x/crypto/ssh` is a library, not a client: `ssh_config` parsing, agent
  support and connection reuse are not included and are not needed for v1.

Fallback: libssh2 (master, with OpenSSL) reading and writing a connection
obtained from `tailscale_dial`. It is feature-complete and BSD-licensed, but
adds a C build chain and has had no tagged release since October 2024.
swift-nio-ssh is rejected as the primary because it lacks RSA and
keyboard-interactive. libssh is rejected because LGPL static linking
conflicts with constraint C4.

### 4.3 Tailscale embedding

Options:

| | A. Own thin Go bridge over `tsnet` | B. `libtailscale` + TailscaleKit as shipped |
|---|---|---|
| What it is | A small Go package in this repository, built with `go build -buildmode=c-archive` into an xcframework. Exposes a C API to Swift. Contains tsnet and the SSH client. | Tailscale's C library and Swift package over tsnet. |
| Licence | tsnet is BSD-3-Clause; bridge code is ours | BSD-3-Clause |
| Maintenance | `tailscale/tailscale` is very active (1.107 dev, Dec 2026) | Active, staffed by Tailscale (about 10 commits Oct to Dec 2026) |
| Node state storage | Custom `ipn.StateStore` (two methods) backed by the iOS Keychain | Files under a directory only; no store hook in the C API |
| SSH routing | Go SSH client on the tsnet `net.Conn` | `tailscale_dial` returns a socketpair fd for a non-Go SSH library, or SOCKS5 on loopback |
| Status and login URL | Direct calls to the in-process `LocalClient` | `tailscale_status_json`, or LocalAPI over the loopback listener |
| Cost | About a few hundred lines of Go to own | No Go to write, but the SSH choice is then limited to section 4.2's fallbacks |

Sources, all **verified** 2027-01-01:
[libtailscale README and `tailscale.h`](https://github.com/tailscale/libtailscale),
[its Swift package](https://github.com/tailscale/libtailscale/tree/main/swift),
[`tsnet.go`](https://github.com/tailscale/tailscale/blob/main/tsnet/tsnet.go),
[`ipn/store.go`](https://github.com/tailscale/tailscale/blob/main/ipn/store.go).

**Decided: option A, a thin Go bridge over `tsnet` that also hosts the
SSH client.** libtailscale's source is the reference for how to build it for
iOS (`make ios` produces an App Store-suitable framework, **verified** in its
Swift README).

Reasons: it is what makes the section 4.2 recommendation possible, it lets
node keys live in the Keychain, and it avoids the loopback listener.

Details the design depends on:

| Topic | Finding | Label |
|---|---|---|
| Login flow | With no auth key and state `NeedsLogin`, tsnet starts an interactive login and publishes an auth URL (`Status.AuthURL`, and `BrowseToURL` on the IPN bus). `Server.Up` blocks until `Running` and does not fail on `NeedsLogin`. The bridge therefore starts the node asynchronously and reports state changes to Swift. | **verified** ([tsnet.go](https://github.com/tailscale/tailscale/blob/main/tsnet/tsnet.go)) |
| Showing the login page | Swift opens the auth URL in `ASWebAuthenticationSession`. There is no callback URL; completion is detected when node state becomes `Running`, and the app then dismisses the sheet. After the app cancels the session, the system does not call its completion handler, so the app must not wait for it. | **verified** on an iPhone (spike S1) |
| Auth keys | Also supported as an advanced option: the user pastes a key. OAuth clients are not offered; they need a secret and suit servers, not a phone app. | **verified** (fields exist); choice is ours |
| Separate device | The embedded node has its own node key and appears as its own device in the tailnet. It is not ephemeral, because an ephemeral phone would be removed while offline and need a new login. | **verified** by design; effect on plan device limits is an **assumption** |
| Node state storage | `ipn.StateStore` is `ReadState` and `WriteState`. The bridge implements it with callbacks into a Swift Keychain store (section 4.6). | **verified** ([store.go](https://github.com/tailscale/tailscale/blob/main/ipn/store.go)) |
| MagicDNS | `Server.Dial` resolves MagicDNS names, including short names, from the netmap before falling back to the system resolver. iOS's own resolver does not know these names, so tailnet hosts are always dialled by name through the bridge. | **verified** ([tsdial.go](https://github.com/tailscale/tailscale/blob/main/net/tsdial/tsdial.go)) |
| Tailscale SSH | Works as an ordinary SSH connection with `none` auth; see section 4.2. | **verified** |
| Expired login | An expired node key puts the node in `NeedsLogin`. `Status.Self.KeyExpiry` allows a warning in advance. Default expiry is 180 days. | State: **verified** ([local.go](https://github.com/tailscale/tailscale/blob/main/ipn/ipnlocal/local.go)). 180 days: **observed** in spike S1 (a node signed in on 1 January 2027 was given a key that expires on 30 June 2027) |
| Binary size | A third-party Flutter plugin reports about 23 MB for an iOS tsnet archive, about 14 MB after App Store compression. | **assumption** (third-party figure, [tsnet_flutter](https://pub.dev/documentation/tsnet_flutter/0.3.0)). First measurement with tsnet 1.106.8 and `ts_omit_logtail`: the device archive is 26.3 MB, and it grows the executable of an unsigned Release build from 1.2 MB to 19.1 MB (8.0 MB when the app bundle is zipped). The App Store download size is still to be read from a TestFlight build |
| Memory | No current figure found for in-app tsnet. The 50 MB-class limits that constrain Tailscale's own app apply to Network Extensions, not to code running inside the app process. | First measurement (spike S1, iPhone Air): 48 MB for the whole app with the node signed in and idle. Not yet measured with a connection open |
| Suspend and resume | tsnet on iOS does not detect that it slept (time-jump detection is compiled out for iOS). UDP sockets are rebound when sends fail. A `rebind` debug action exists, and tsnet's own comment says a rebind should be followed by a re-STUN. On Apple systems tsnet also expects the app to name the interface that carries the default route (`netmon.UpdateLastKnownDefaultRouteInterface`), as Tailscale's own apps do from `NWPathMonitor`. So on every new network path and on every foreground the app tells the bridge the current interface; the bridge passes it on, makes the node re-read the network, rebinds and re-STUNs. If a dial then fails, the node is restarted. | Source facts **verified** ([netmon.go](https://github.com/tailscale/tailscale/blob/main/net/netmon/netmon.go), [debug.go](https://github.com/tailscale/tailscale/blob/main/ipn/localapi/debug.go), `defaultroute_darwin.go`, `magicsock.go` at v1.106.8). Spike S1 on an iPhone: a rebind alone was enough after 4 minutes suspended on the same Wi-Fi, and was not enough after a change from Wi-Fi to cellular. With the interface report the same change recovered without a restart, 1.45 seconds after the app became active, and after 1 hour 17 minutes suspended it recovered without a restart in 1.92 seconds: **verified** on an iPhone |
| Loopback listener | The SOCKS5 and LocalAPI loopback listener goes stale after iOS suspends the app. The recommended design never uses it. | **verified** ([tailscale#20060](https://github.com/tailscale/tailscale/issues/20060), open) |
| SSH connections across suspend | Assumed dead after any suspend longer than a few seconds. The state machine always opens a new SSH connection. | **assumption**, conservative |
| Log upload | tsnet uploads node logs to Tailscale's log service by default. OwnTerm disables this with the build tag `ts_omit_logtail`, set in `scripts/build-bridge.sh`: with it, tsnet returns before it creates the uploader. The bridge also calls `envknob.SetNoLogsNoSupport()`, which tells the control server that the node sends no logs; tsnet's own uploader does not consult that setting, so the tag is the switch that matters. | **verified** in source at v1.106.8 (tsnet.go, `feature/buildfeatures`); not yet confirmed by inspecting traffic (M1 exit criterion) |
| Custom control server | `ControlURL` is supported, so Headscale can be a hidden setting. | **verified** |
| Dependency licences | tailscale BSD-3-Clause, wireguard-go MIT, gVisor Apache-2.0. Tailscale publishes the full list for Apple platforms. No GPL entry was found by search; a line-by-line audit is a release task. | **verified** ([licenses/apple.md](https://github.com/tailscale/tailscale/blob/main/licenses/apple.md)) |
| App Store precedent | Several App Store terminal apps state that they embed tsnet without a VPN extension. | **assumption** (search results only) |
| Naming | "Tailscale" is a trademark. The app says "works with Tailscale", uses no Tailscale logo, and states that it is not affiliated. | **assumption**; ask Tailscale before launch |

Risks: resume behaviour on a real device is unproven; memory and size are
unmeasured; tsnet has no API stability promise across releases, so the bridge
pins a Tailscale version and upgrades deliberately.

Fallback: option B with the `tailscale_dial` fd handed to libssh2, node state
in files protected by iOS data protection.

### 4.4 tmux integration

The choice is between two ways of attaching:

- **Plain:** run tmux in a PTY. tmux draws its screen into the app's
  terminal.
- **Control mode:** run tmux with `-C` or `-CC`. tmux sends a text protocol:
  pane output as `%output` lines, command replies between `%begin` and `%end`.
  The app feeds each pane's output to its own local terminal emulator.

Findings, mostly from spike S2 (tmux 3.4 on Linux, see [Appendix A](#appendix-a-spikes)):

| Question | Plain | Control mode |
|---|---|---|
| Does the app receive scrollback? | No. tmux switches the outer terminal to the alternate screen and sends only visible rows: 7 of 200 lines on attach. **tested** | Yes. `capture-pane -p -J -S -` returned all 200 lines. **tested** |
| Native selection across scrollback | Not possible; the app never has the text. Selection beyond the screen needs tmux copy mode. | Possible; the local emulator holds the history. |
| Wrapped lines | Correct only for a single full-width pane, where tmux emits the long line unbroken and the outer terminal wraps it. In a split pane tmux sends a hard line break at each row. **tested** | Correct. Live output is the program's raw bytes, and `-J` joins wrapped history lines. History reflows on resize. **tested** |
| OSC 52 | Forwarded to the outer terminal when `set-clipboard` is `on` and the outer `TERM` is `xterm*`. The tmux default is `external`, which blocks programs inside tmux from setting the clipboard. Forwarding **tested**; default **verified** ([tmux wiki, Clipboard](https://github.com/tmux/tmux/wiki/Clipboard)) | The raw OSC 52 sequence arrives in `%output`, and the local emulator handles it. **tested** |
| Bracketed paste | tmux enables it on the outer terminal. **tested** | The app pastes with tmux's own paste command so tmux applies the pane's paste mode. **assumption** (S2 follow-up) |
| Mouse and scrolling | Scroll gestures must be translated to tmux mouse events or copy mode. With `mouse on`, native selection and tmux compete. **verified** ([tmux FAQ](https://github.com/tmux/tmux/wiki/FAQ)) | Native scrolling of the local buffer. |
| Server requirements | Any tmux | tmux 3.2 or later for flow control (`pause-after`). **verified** ([Control-Mode wiki](https://github.com/tmux/tmux/wiki/Control-Mode), tmux `CHANGES`) |
| Client complexity | Almost none | A protocol client: parser, command queue, attach synchronisation, per-pane emulators. No Swift library exists; iTerm2's is GPLv2 and cannot be reused. **verified** (search and licence) |

tmux versions in current distributions: Ubuntu 22.04 has 3.2a, Ubuntu 24.04
has 3.4, RHEL and Alma 9 have 3.2a, Debian 13 has 3.5a, Homebrew has 3.8b.
RHEL 8 has 2.7. Ubuntu figures are **verified**
([packages.ubuntu.com](https://packages.ubuntu.com/search?keywords=tmux));
the others are **assumptions** from search results.

**Decided: control mode is the primary integration. Plain mode is the
automatic fallback.** The product's second goal cannot be met in plain mode,
because the app never receives the scrollback.

How it works:

1. After authentication the app runs a probe on an exec channel
   (`TmuxProbe` in `TmuxKit`). It prints the path of tmux, `tmux -V`, and the
   session list described under "Choosing a session" below. A command run
   over SSH gets a short search path that on a Mac leaves out Homebrew and
   MacPorts, so the probe also looks in `/opt/homebrew/bin`,
   `/usr/local/bin` and `/opt/local/bin`, and the app starts tmux by the
   full path the probe printed. **tested** against the containers; the
   missing folder on a Mac was seen on the development Mac.
2. tmux 3.2 or later: the app starts tmux in control mode on a channel
   **with a PTY**: `tmux -u -CC attach-session` for an existing session,
   `tmux -u -CC new-session -s <name>` for a new one. **tested** over SSH
   against tmux 3.4.

   The PTY is what removes the tmux client when the connection is lost: the
   kernel hangs the client up. The first design ran `tmux -C` on plain
   pipes. There, a client whose connection ended while a pane was writing
   stayed behind as a process, and a tmux server with such a client could
   not exit: once the last session closed it refused every new session with
   "server exited unexpectedly" until the process was killed by hand.
   **tested** both ways; `aLostConnectionLeavesNoClientBehind` keeps it so.

   What the PTY changes: the stream starts with `ESC P 1000p`, lines end
   with CR LF, and `ESC \` follows `%exit`; the parser reads both forms.
   tmux refuses a terminal type the server does not know, so the app asks
   for `dumb`. The client sends nothing until tmux has answered the command
   that started it, because until then the terminal echoes. A command line
   of 20 kB arrives whole through a PTY on Linux and on macOS (**tested**
   on the development Mac); pasted text is still sent in pieces.
3. On attach the app brings its terminal up to date from a snapshot of the
   pane, and only then applies `%output`. iTerm2 works the same way
   (**verified**,
   [TmuxWindowOpener.m](https://github.com/gnachman/iTerm2/blob/master/sources/tmux/TmuxWindowOpener.m),
   read for behaviour only; no code is copied). Built as
   `TmuxCommand.snapshot`, `PaneSnapshot` and `PaneRestore` in `TmuxKit`
   and `TmuxPaneBackend` in `SessionCore`; **tested** against tmux 3.4 with
   a shell, vim and htop.

   The snapshot is one line of four commands:

   | Command | Gives |
   |---|---|
   | `display-message -p -t %N '<format>'` | Size, history length, cursor, the alternate screen's saved cursor, and the modes: cursor keys, keypad, insert, wrap, origin, mouse, scroll region, tab stops, title |
   | `capture-pane -p -e -J -t %N -S 0` | The visible screen, with colours |
   | `capture-pane -p -e -J -t %N -q -a -S 0` | The main screen behind an alternate one; with `-q` an empty line if there is none |
   | `capture-pane -p -e -J -t %N -S -<limit> -E -1` | The history above the screen |

   It is one line because tmux runs the commands of a line with nothing in
   between, so the state and the text belong to the same moment. Two things
   about such a line were learnt and are **tested** (tmux 3.4 and 3.8a):
   each command gets a reply block of its own, and a command that fails
   ends the line, so fewer blocks come back. The client counts on both.
   With no history tmux turns the last range around and prints the
   screen's first row; the app ignores that reply when the history length
   is 0.

   The terminal is reset and fed the snapshot as ordinary output: the
   history lines, which scroll up through the screen as they once did; line
   feeds that push them above it; the main screen; for a full-screen
   program the saved cursor, the switch to the alternate screen and that
   screen; then the modes that differ from a reset terminal, and the
   cursor. So leaving vim brings back the shell's screen, though the
   terminal never saw the shell draw it. Details that matter:

   - tmux writes a colour only where it changes and carries it from one
     line to the next. The app ends each line with a reset and sets the
     carried colours again on the next, because a terminal fills a row
     that scrolls in with the colour of the moment.
   - `-J` gives a wrapped line as one line, and the terminal wraps it
     again. The app follows the line's width itself (escape sequences,
     wide and joining characters) to know whether it ended in the last
     column, where the rest of the row must not be cleared.
   - Not restored, because tmux does not tell: the colours a program had
     set for text it has not written yet, and its character set. Programs
     set both before they write.

   The snapshot's replies and the pane's output come on one stream, and the
   client hands both to the backend in that order. Output that arrives
   before the replies is already in the snapshot and is dropped; output
   after them is applied. A new snapshot is taken when the shown pane
   changes, when its size changes (`%layout-change`), and after a pause
   (step 5). A pane that cannot be read three times in a row ends the
   backend instead of being asked for again.
4. Keystrokes are sent with `send-keys`. The app reports its size with
   `refresh-client -C`.
5. Flow control uses `pause-after`. After a `%pause` the app resumes the pane
   and re-synchronises it as in step 3, because tmux does not send later
   what a pane wrote while it was paused. tmux reports a resume the client
   asked for inside that command's reply, not as a notification.
   **tested**: a reader held for three seconds under `yes` gets `%pause`,
   and output flows again after the resume.

   Two things about flow control were learnt from tmux 3.4 and are
   **tested**:

   - A pause is not certain. When nothing is queued for the client at the
     moment it stalls, tmux holds the program back instead, and output
     simply continues when the client reads again.
   - tmux 3.4 can stop writing to a client for good. If it pauses a pane
     while other notifications (a renamed window, a session created by
     another client) are queued behind that pane's output, it queues
     `%pause` as well and never sends anything again, not even replies.
     The client therefore watches for silence: when tmux owes an answer
     and sends nothing for 15 seconds, the client ends as unresponsive and
     the session layer attaches again, which gives a working client and
     the same re-synchronisation a pause needs. Without `pause-after` this
     cannot happen, but then tmux keeps all output for a slow control
     client in memory once any other client is attached, and drops the
     control client after five minutes. The plan keeps `pause-after`.

The control-mode client is `TmuxControlClient` in `TmuxKit`. Replies find
their commands by order, so it never sends a line tmux would not answer (an
empty line detaches; a comment gets no reply), and for a line of several
commands it knows how many replies to expect. Everything else goes to one
handler, in order, and the client does not read on until the handler
returns: that is what carries backpressure from the terminal to tmux's flow
control. The backend's events are pulled by the terminal one at a time; when
more than 1 MB of output waits, the backend stops taking from the client.
**tested** against tmux 3.4: a terminal held for four seconds under `yes` is
started over from a snapshot and shows what tmux shows.

v1 keeps control mode small: tmux windows appear as native tabs, and one
pane is shown at a time with a pane switcher. Drawing split layouts natively
is out of scope.

Servers without tmux, or with tmux older than 3.2:

| Server | Behaviour |
|---|---|
| tmux older than 3.2 | Plain tmux in a PTY, with the same `attach-session` and `new-session` commands and the same session chooser. Sessions persist. Selection covers the visible screen; older text needs tmux copy mode. The app adds `set-clipboard on` for its own client only if the user allows it. |
| No tmux | A normal login shell in a PTY. The app shows a persistent notice that the session will end when the connection drops. Local scrollback and selection work fully. On reconnect the user gets a new shell. |

The user can also force plain mode or no tmux per host.

#### Choosing a session

The project owner's requirement: when the user opens a host, the app shows
the tmux sessions that exist there to connect to, or offers to create a new
one, which the user either names or lets the app name.

| Topic | Design | Label |
|---|---|---|
| Listing | The probe ends with `tmux -u list-sessions -F` and a format of fields separated by colons: session id, number of windows, number of attached clients, creation time, last activity, and the name last. A tab cannot separate them: tmux prints it as `_`. tmux never leaves a colon in a name, and with the name last even that is not relied on. `-u` is needed for names that are not ASCII. With no tmux server running the command fails and the list is empty. Sessions not created by OwnTerm are listed like any other. | **tested** against tmux 3.4 |
| The chooser | A sheet over the connecting screen. One row per session: name, windows, "attached elsewhere" if a client is attached, and last activity, most recent first. Below them, "New session". With no sessions the sheet shows only the new-session form. | design |
| New session | A name field that already holds a generated name. The user keeps it with one tap or types another. | design |
| Generated names | Two short words from a list built into the app, such as `amber-fox`: lower-case letters and a hyphen, so they need no quoting and read well in the "Continue" list on another device. A name already in the session list is drawn again. | **assumption**: the style is the project owner's to confirm |
| Typed names | tmux changes five characters in a new session's name, so the app does not accept them: `.` and `:` become `_`, `#` starts a format, a backslash is doubled, and a `$` before a letter gets two backslashes. A name must start with a letter or a digit, must not be empty or longer than 64 characters, and must not equal an existing one. Spaces, quotes and letters of any script are kept as typed. | **tested** against tmux 3.4 (`SessionName`, `probesBothServers`) |
| Creating and attaching | Creating uses `new-session -s <name>` without `-A`, so a name that turns out to exist is an error the user sees ("duplicate session"), never a silent attach to a session they did not pick. From the chooser the app attaches by the session id the probe has just listed (`attach-session -t '$3'`), which finds the session whatever its name holds. A reconnect knows the name and not the id, and uses `attach-session -t =<name>`; the `=` makes tmux match the name exactly and not by prefix. | **tested**. Limit: `=<name>` does not find a session made outside the app whose name holds a `$` before a letter, because tmux lists such a name in a form it does not match. A reconnect to such a session ends at the chooser. `=` needs tmux 2.1 or later |
| Names from the server | A session name is text from the server. The app shows it with control characters removed, and always passes it back as one shell-quoted argument. | design (threat T5 applies: the server is not trusted with the app's UI) |
| When the chooser appears | Only when the user opens a host from the host list. Automatic reconnects, the return from the background, "Continue" and Handoff already name their session and never show it. | design; keeps goal 2, reconnecting with no prompt |
| Default session | A host may name a default session. Opening that host attaches to it at once, creating it if it is missing, with no chooser; the chooser stays reachable from the session's menu. Without a default the chooser appears. | **assumption**: offered so that a host with one long-lived session still opens in one tap; the project owner may drop it |
| Not in v1 | Renaming and killing sessions from the chooser. | scope |

Risks:

- The control-mode client is the largest piece of original code in v1.
  Mitigation: it is a pure Swift package with no UIKit dependency, developed
  and tested against real tmux in a container (section 10).
- Restoring a pane that is in the alternate screen (vim, htop) and restoring
  terminal modes on attach are where other clients have had bugs.
  **assumption** that `capture-pane -a` and format queries are enough; M2
  proves it.
- A very fast producer (`yes`, large `cat`) must not stall the UI; this is
  what `pause-after` is for.

Fallback: ship v1 with plain mode only and native selection limited to the
screen, with control mode following. This would weaken goal 2 and is only
for the case where M2 fails.

### 4.5 Password flow

What the system allows, all **verified** in Apple's documentation unless
marked:

| Question | Answer | Source |
|---|---|---|
| Can the user fill a password for a host the app has no associated domain for? | Yes, manually. "The key icon gives users access to all the credentials saved on the device, while the QuickType bar includes any credentials for your associated domains." | [About the Password AutoFill workflow](https://developer.apple.com/documentation/security/about-the-password-autofill-workflow) |
| Can the app get one-tap suggestions for arbitrary SSH hosts? | No. Suggestions are limited to associated domains, and the system fetches `apple-app-site-association` from each one, so only domains the developer controls qualify. | [Password AutoFill](https://developer.apple.com/documentation/security/password-autofill) |
| Would associating `ownterm.app` help? | No. It would only suggest credentials saved under `ownterm.app`, which is wrong for per-host passwords. | inference from the above |
| Can the app save a host's password into Apple Passwords? | No. The save prompt, `SecAddSharedWebCredential`, and the newer `ASCredentialDataManager.save` (iOS 26.2) all require the domain to be an associated domain of the app. | [WWDC18 session 204](https://developer.apple.com/videos/play/wwdc2018/204/), [SecAddSharedWebCredential](https://developer.apple.com/documentation/security/secaddsharedwebcredential(_:_:_:_:)), [ASCredentialDataManager](https://developer.apple.com/documentation/authenticationservices/ascredentialdatamanager/save(password:for:title:anchor:)) |
| Can the app open a Passwords entry or read entries? | No public API or URL scheme was found. | [ASSettingsHelper](https://developer.apple.com/documentation/authenticationservices/assettingshelper); absence is an **assumption** |
| Which views can receive a fill? | `UITextField`, `UITextView`, and custom `UITextInput` views. | [Enabling Password AutoFill on a text input view](https://developer.apple.com/documentation/security/enabling-password-autofill-on-a-text-input-view) |
| What must the app do during Face ID? | The app resigns active while the system authenticates. The password field must stay on screen or the fill fails. | workflow document above |

Options:

| | A. Native password sheet | B. Fill into the terminal view |
|---|---|---|
| How | When the server asks for a password, show a sheet with a read-only user and host line and a `SecureField` with content type `.password`. | Let the terminal's `UITextInput` view receive the fill at a shell-style prompt. |
| Pros | Documented path. The password never enters the terminal buffer. Works for password auth, keyboard-interactive prompts with echo off, and key passphrases. | No extra UI. |
| Cons | One more sheet. | AutoFill heuristics expect form fields (**assumption** that it would work at all). The terminal cannot reliably know a prompt is a password prompt. |

**Recommendation: option A.** The app saves nothing to Apple Passwords and
reads nothing from it. It offers its own optional save.

Exact user steps, first connection with a password stored in Apple Passwords:

1. Before connecting, once: the user adds an entry in the Passwords app with
   the host name as the website, plus user name and password. OwnTerm's host
   editor explains this. Whether Passwords accepts a bare host name or IP
   address as the website is an **assumption** (spike S3).
2. The user taps the host in OwnTerm. The server requests a password and the
   password sheet appears with the keyboard up.
3. The user taps the key icon above the keyboard, or "Passwords".
4. Face ID or Touch ID.
5. The system's password list appears, headed "Choose a password to use for
   "OwnTerm"". iOS is not told the host, so it cannot suggest this host's
   entry. The user types part of the entry's name in the search field and
   taps the entry.
6. iOS asks: "Use the password for "(entry)" with the app "OwnTerm"?" with
   the choices Use Password Once, Use & Add App, and Cancel. The user taps
   Use & Add App, which adds OwnTerm to the entry.
7. The field is filled. The user taps Connect.
8. After a successful login, OwnTerm asks once: "Save this password in
   OwnTerm?" If yes, it is stored in the Keychain and synced through iCloud
   Keychain (section 4.6). Later connections, on any of the user's devices,
   need only Face ID.

A user who declines the OwnTerm save still has a short path next time. Once
an entry has OwnTerm added, the sheet offers "Choose a saved password to
use": each such entry, shown by its user name and marked "password for this
app", then any other password manager, then Passwords for the full list.
The search of step 5 is needed only for an entry not yet added.

Steps 2 to 7 and that list were seen on an iPhone in spike S3:
**verified**. Step 6 was not in the plan before that run.

**Decision** (project owner, 1 January 2027): the app advises Use & Add
App. The entries added to OwnTerm then form the user's list of server
passwords, which is more useful than a search each time.

Risks:

- The list belongs to OwnTerm as a whole, not to one host: it is the same
  on every host's sheet, and the user picks the entry. A wrong pick sends
  one server's password to another server. The sheet names the user and
  host above the field so that the pick can be checked against them.
- The list showed an entry by its user name only, not by its title. Two
  servers with the same user name may be hard to tell apart there. Not
  tested yet (spike S3).
- Users may expect OwnTerm to write to Apple Passwords, which it cannot.
  The host editor states this plainly.

Fallback: if S3 shows AutoFill is unreliable for such a field, the sheet
still works with paste and with the app's own Keychain.

### 4.6 Storage and sync

iCloud sync is in v1, as the project owner decided: a session started on
iPhone must be resumable on iPad. That needs four things on the second
device: the host record, a way to authenticate, the host's known key, and
the tmux session name. The session itself already lives on the server. A
host can have several sessions, each with its own record.

#### Where each kind of data lives

| Data | Options considered | Recommendation | Syncs |
|---|---|---|---|
| Hosts, settings, session records | `CKSyncEngine` on the CloudKit private database; `NSUbiquitousKeyValueStore`; SwiftData with CloudKit | **Local JSON files as the source of truth, mirrored by `CKSyncEngine`** to a custom zone in the user's private database. Host names, user names and addresses go in `encryptedValues`. | yes |
| Software private keys (Ed25519, imported RSA and ECDSA) | iCloud Keychain; CloudKit; device-only Keychain | **Keychain items with `kSecAttrSynchronizable`**, accessibility `WhenUnlocked`. Each key can instead be marked "this device only". | yes, per key |
| Known host keys | iCloud Keychain; CloudKit; local file | **Synchronisable Keychain items**, one per host and port. They are small, and their integrity matters as much as a key's. | yes |
| Saved passwords | iCloud Keychain; device-only Keychain | **Synchronisable Keychain items.** | yes |
| Secure Enclave P-256 keys | | Offered per key as the "this device only" choice. Public key type `ecdsa-sha2-nistp256`. | no, cannot |
| Tailscale node state | Files; Keychain through a custom state store | **Keychain**, `AfterFirstUnlockThisDeviceOnly`. Each device is its own tailnet node and signs in once. | no, must not |
| Terminal contents and scrollback | | Not stored. The second device gets scrollback from tmux on attach (section 4.4). | no |

Why two stores: iCloud Keychain is end-to-end encrypted for every user, so
it takes everything that grants or establishes trust. CloudKit takes the
structured, non-secret records, where change tracking and per-record
conflict handling are worth having.

Why not the alternatives for hosts:

- `NSUbiquitousKeyValueStore` is the least code, but Apple says not to put
  personal information in it because it is stored unencrypted on disk, and
  it is capped at 1 MB and 1,024 keys. It is the fallback.
- SwiftData with CloudKit forbids unique constraints, allows only additive
  schema changes once in production, and hides sync behind a framework that
  is hard to test. The data here is too small to need it.

#### Key type default

With sync on, **the default for a new key is Ed25519 stored in iCloud
Keychain**, labelled "All my devices". Secure Enclave P-256 is the other
choice, labelled "This device only". Without a synced key the second device
cannot authenticate until the user authorises a separate key on the server,
which defeats the goal. With sync off, Secure Enclave remains the default.

This trades hardware binding for cross-device use. The project owner
approved it.

#### How resume on another device works

1. On iPhone, when a session reaches `Attached` with tmux, the app writes a
   session record: host ID, tmux session name, device name, last-active
   time. It updates the time when the app goes to the background.
2. While the session is on screen, the app also advertises an
   `NSUserActivity` with the host ID and session name for Handoff.
3. On iPad, OwnTerm fetches changes when it comes to the foreground. The
   host list shows a "Continue" section with sessions last active on other
   devices. If Handoff is available, the system also offers the app in the
   Dock.
4. The user taps the session. The iPad connects with its own transport (its
   own tailnet node if the host is on the tailnet), finds the host key
   already trusted, authenticates with the synced key, and attaches to the
   same tmux session name. Control-mode attach delivers the scrollback.
5. If the iPhone is still attached, tmux serves both clients. Normally it is
   not, because the app detaches when backgrounded (section 7).

Hosts without tmux have no session record and cannot be resumed.

#### Conflicts, deletion and account changes

| Case | Behaviour |
|---|---|
| Same host edited on two devices | Per record, the later modification wins. Records are small and edits are rare; no field-level merge in v1. |
| Delete | Propagates to all devices. Deleting a host also deletes its saved password and known key everywhere. A key is deleted everywhere only after a confirmation that names the consequence. |
| Known key differs between devices | Whichever device connects next sees a mismatch against the synced key and blocks, exactly as for a local mismatch (section 7). |
| iCloud signed out, or iCloud Keychain off | The app keeps working from local data. CloudKit sync pauses; synchronisable Keychain items stay on the device (**assumption**). Settings shows the state. |
| Apple Account changed | Local data is kept but detached from sync until the user chooses to merge into the new account or start clean. |
| Keychain reset (encrypted CloudKit data lost) | The zone is deleted, recreated and re-uploaded from the local files, as Apple's documentation prescribes. |
| Sync turned off in OwnTerm | Nothing is deleted. New changes stay local. Existing synchronisable keys remain in iCloud Keychain until the user converts or deletes them. |

#### Facts behind these choices

**Verified** in Apple's documentation unless marked:

- `kSecAttrSynchronizable` syncs passwords, certificates and keys through
  iCloud Keychain, cannot be combined with `ThisDeviceOnly` accessibility,
  and updates or deletes affect every device's copy
  ([kSecAttrSynchronizable](https://developer.apple.com/documentation/security/ksecattrsynchronizable)).
- iCloud Keychain is end-to-end encrypted whether or not Advanced Data
  Protection is on. Source: an Apple engineer's statement on the
  [Developer Forums](https://developer.apple.com/forums/thread/93373);
  Apple's security overview could not be read, so **assumption**.
- Whether a synchronisable item may also carry an access-control flag such
  as `.userPresence` is not documented. The design assumes it may not and
  gates synced secrets with an app-level Face ID check (`LAContext`)
  instead. **assumption**; M5 tests it. This gate is weaker than Keychain
  access control: the system does not enforce it.
- No notification of remote Keychain changes is documented. The app
  re-reads synchronisable items on foreground. **assumption** that none
  exists.
- `CKSyncEngine` is available from iOS 17, needs the CloudKit and remote
  notifications entitlements, stays dormant with no account and reports
  account changes to the app
  ([CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5)).
- CloudKit `encryptedValues` are encrypted with key material from the
  user's iCloud Keychain, cannot be indexed, and are lost if the user resets
  their Keychain
  ([Encrypting user data](https://developer.apple.com/documentation/cloudkit/encrypting-user-data)).
  That they are end-to-end encrypted only with Advanced Data Protection is
  an **assumption** from search results.
- CloudKit private data counts against the user's iCloud storage
  ([quotaExceeded](https://developer.apple.com/documentation/cloudkit/ckerror/code/quotaexceeded)).
  OwnTerm's records are kilobytes.
- Handoff needs `NSUserActivity` with `isEligibleForHandoff`, a payload
  under 3 KB, and the same Apple Account on both devices; only the current
  activity of a foreground app is offered
  ([NSUserActivity](https://developer.apple.com/documentation/foundation/nsuseractivity),
  [Implementing Handoff](https://developer.apple.com/documentation/foundation/implementing-handoff-in-your-app)).
  Handoff is therefore a shortcut. The "Continue" list comes from synced
  records and works when the iPhone is locked or elsewhere.
- The Secure Enclave supports only NIST P-256 for signing keys, cannot import
  keys, and its stored representation works only on the same device
  ([Protecting keys with the Secure Enclave](https://developer.apple.com/documentation/security/protecting-keys-with-the-secure-enclave),
  [Storing CryptoKit keys in the Keychain](https://developer.apple.com/documentation/cryptokit/storing-cryptokit-keys-in-the-keychain)).
- iOS 26 adds post-quantum Secure Enclave key types (ML-KEM, ML-DSA)
  ([SecureEnclave.MLKEM768](https://developer.apple.com/documentation/cryptokit/secureenclave/mlkem768)).
  SSH has no user-key type for them, so they are not used.
- `NSUbiquitousKeyValueStore` limits and the warning about personal data
  ([NSUbiquitousKeyValueStore](https://developer.apple.com/documentation/foundation/nsubiquitouskeyvaluestore)).
- SwiftData with CloudKit constraints
  ([Syncing model data](https://developer.apple.com/documentation/swiftdata/syncing-model-data-across-a-persons-devices)).

The Secure Enclave signature is raw `r || s`; SSH needs the two values
encoded as integers inside the signature blob. This conversion is standard
but is an **assumption** here until a test signs against a real `sshd`.

The app fetches CloudKit changes when it comes to the foreground and does
not declare the remote-notification background mode. That `CKSyncEngine`
works acceptably with the push entitlement alone is an **assumption**; if it
does not, the background mode is added, which is its documented purpose.

Risks:

- Sync bugs lose or duplicate data. Mitigation: local files stay the source
  of truth, merge logic is pure and unit-tested, and deletes of keys need
  confirmation.
- A synced private key is exposed to any device in the user's iCloud
  Keychain circle. Section 9 covers this.
- Two stores can disagree briefly: a host record can arrive before its key.
  The UI shows "waiting for key from iCloud" instead of failing.
- Users with iCloud Keychain off get hosts but no keys on the second device.
  The app detects missing keys and says why.

Fallback: hosts and session records in `NSUbiquitousKeyValueStore`, with
host names accepted as unencrypted metadata; secrets unchanged.

### 4.7 Minimum iOS version

**Decided by the project owner: iOS 27.0 and iPadOS 27.0.**

| | iOS 27.0 (chosen) | iOS 26.0 | iOS 18.0 |
|---|---|---|---|
| Reach | Not published by Apple yet | 79% of all iPhones and 68% of all iPads on 7 June 2026, before iOS 27 shipped | Higher; no longer published |
| Test effort | One OS generation, one design system | Two OS generations | Two visual designs (before and after iOS 26's redesign) and more `#available` branches |
| APIs | Everything current, no availability checks | All essentials present | All essentials present |

The iOS 26 figures are **verified** at
[developer.apple.com/support/app-store](https://developer.apple.com/support/app-store/);
that page showed no iOS 27 figures on 2027-01-01. That iOS 27 shipped in
September 2026 and runs on the same devices as iOS 26 is an **assumption**
from press reports; if it holds, the chosen floor excludes no hardware that
an iOS 26 floor would include, only users who have not updated.

Reasons: it minimises test effort for one developer, and the app is new, so
there is no installed base on older systems to keep.

No dependency needs this floor: SwiftTerm needs iOS 14, the Go archive builds
for iOS 12 and later, and libtailscale's Swift package states iOS 17 (all
**verified** in the respective repositories). App Store uploads currently
require at least the iOS 26 SDK
([upcoming requirements](https://developer.apple.com/news/upcoming-requirements/), **verified**);
a deployment target of 27 means building with the iOS 27 SDK.

Risk: smaller reach at launch, more so on iPad, where adoption of new
releases has been slower. Fallback: lower the floor to iOS 26 if requests
justify it. The architecture does not depend on iOS 27-only API, and any use
of one must stay optional to keep that fallback open.

### 4.8 Platform facts the design relies on

| Fact | Label |
|---|---|
| While an app is suspended the system may close its sockets; the advice is to close on background and reopen on foreground. | **verified** ([TN2277](https://developer.apple.com/library/archive/technotes/tn2277/_index.html)) |
| `beginBackgroundTask` gives a short, finite time after backgrounding. OwnTerm uses it only to detach cleanly, never to stay connected. The usual figure of about 30 seconds is an **assumption**. | **verified** ([beginBackgroundTask](https://developer.apple.com/documentation/uikit/uiapplication/beginbackgroundtask(expirationhandler:))) |
| `BGContinuedProcessingTask` (iOS 26) is for finite, user-started work with progress. It does not fit an idle SSH session and is not used. | **verified** ([Performing long-running tasks](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados)) |
| App Review guideline 2.5.4 limits background modes to their intended purposes. OwnTerm declares no background modes for connections. CloudKit sync is fetched in the foreground (section 4.6). | **verified** ([guidelines](https://developer.apple.com/app-store/review/guidelines/)) |
| Apps using standard encryption not provided by the OS (Go's crypto, WireGuard) must declare it, may need a yearly US self-classification report, and need a French declaration to distribute in France. France is left out of the release (assumption A11), as is any other country or region that turns out to need extra filings. | **verified** ([export compliance](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption)) |

## 5. Module structure

The app is one Xcode app target plus local Swift packages, and one Go module
built into an xcframework. Dependencies point inward: UI depends on session
logic, session logic depends on protocols, and only adapter modules import
third-party code.

| Module | Language | Contains | May import |
|---|---|---|---|
| `OwnTermApp` | Swift, SwiftUI | App entry, composition root, scene lifecycle, host list, settings, password and host-key sheets | every module below |
| `TerminalUI` | Swift, UIKit | Terminal view wrapper, selection and edit menu, keyboard accessory, hardware shortcuts; the SwiftTerm adapter | `Core`, SwiftTerm |
| `SessionCore` | Swift | Connection state machine, reconnect policy, tmux attach logic, choice of terminal backend | `Core`, `TmuxKit` |
| `TmuxKit` | Swift, Foundation only | Control-mode parser, command queue, pane model | `Core` |
| `BridgeKit` | Swift | Implementations of the transport and SSH protocols on top of the Go bridge's C API | `Core`, `OwnTermBridge` |
| `CredentialKit` | Swift | Keychain access (device-only and iCloud Keychain items), Secure Enclave keys, known-hosts store, saved passwords, Tailscale state store | `Core`, Security, CryptoKit |
| `Storage` | Swift, Foundation only | Host list, settings and session records as JSON files; record merge rules | `Core` |
| `SyncKit` | Swift | `CKSyncEngine` adapter that mirrors `Storage` records to the user's private CloudKit database; account state; Handoff activity | `Core`, `Storage`, CloudKit |
| `Core` | Swift, Foundation only | Value types (`Host`, `Endpoint`, `TerminalSize`, errors) and all protocols in section 6 | nothing |
| `OwnTermBridge` | Go, C header | `tsnet` node, `x/crypto/ssh` client, callbacks to Swift | tailscale.com, golang.org/x/crypto |

```mermaid
graph TD
    App[OwnTermApp<br/>SwiftUI] --> TerminalUI
    App --> SessionCore
    App --> BridgeKit
    App --> CredentialKit
    App --> Storage
    App --> SyncKit
    SyncKit --> Storage
    SyncKit --> Core
    SyncKit --> CloudKit[(CloudKit)]
    TerminalUI --> Core
    TerminalUI --> SwiftTerm[(SwiftTerm)]
    SessionCore --> TmuxKit
    SessionCore --> Core
    TmuxKit --> Core
    BridgeKit --> Core
    BridgeKit --> Bridge[OwnTermBridge<br/>Go xcframework]
    Bridge --> Tsnet[(tsnet)]
    Bridge --> GoSSH[(x/crypto/ssh)]
    CredentialKit --> Core
    Storage --> Core
```

Rules:

- `SessionCore` and `TmuxKit` never import UIKit, SwiftTerm or the bridge.
  They build and test on Linux and macOS, which is what makes the container
  tests in section 10 possible.
- Only `OwnTermApp` knows concrete types. It constructs the adapters and
  passes them to `SessionCore` as protocol values.
- Replacing SwiftTerm touches `TerminalUI` only. Replacing the Go SSH client
  or the Tailscale embedding touches `BridgeKit` and `OwnTermBridge` only.
- `Storage` owns the records and the merge rules and knows nothing about
  CloudKit. `SyncKit` only moves records. The app works with `SyncKit`
  absent, which is also how tests run.
- The Go bridge holds no policy. It does not decide whether a host key is
  trusted, which credential to use, or when to reconnect. It asks Swift.

## 6. Key protocols

Sketches, not final signatures. All live in `Core`.

### Transport

In the recommended design the byte stream stays inside the Go bridge, so the
Swift-side transport is about readiness and routing, not reading and
writing.

```swift
/// A way of reaching hosts: the device's own network, or the embedded tailnet node.
public protocol Transport: Sendable {
    var kind: TransportKind { get }                       // .direct, .tailnet
    var status: AsyncStream<TransportStatus> { get }      // .stopped, .starting, .ready,
                                                          // .needsLogin(URL?), .failed(Error)
    /// Returns when a dial can be attempted. Throws `.needsLogin` rather than waiting for the user.
    func prepare() async throws
    /// Called on foreground and on network path changes.
    func refresh() async
}

/// Extra controls for the tailnet transport.
public protocol TailnetNode: Transport {
    func startLogin() async throws -> URL                 // auth URL to present
    func logout() async
    var identity: TailnetIdentity? { get async }          // tailnet name, node name, key expiry
}
```

### SSH session

Built in milestone M1: the protocols are in `Sources/Core/SSH.swift` and
`BridgeKit` implements them on the Go bridge. In outline:

```swift
public protocol SSHConnector: Sendable {
    /// Connects and authenticates. The time limit does not run while the delegate answers.
    func connect(to endpoint: Endpoint, user: String, route: Route,   // .direct, .tailnet
                 handshakeTimeout: Duration, auth: any SSHAuthDelegate) async throws(SSHError) -> any SSHSession
}

/// Every decision the SSH layer cannot make alone.
public protocol SSHAuthDelegate: Sendable {
    func verify(hostKey: HostKey, for endpoint: Endpoint) async -> Bool
    func privateKeys(for endpoint: Endpoint, user: String) async -> [PrivateKeyFile]
    func password(for endpoint: Endpoint, user: String, attempt: Int) async -> String?   // nil gives up
    func answer(_ challenge: InteractiveChallenge, for endpoint: Endpoint, user: String) async -> [String]?
    func show(banner: String, for endpoint: Endpoint) async
}

public protocol SSHSession: Sendable {
    var serverVersion: String { get }
    var disconnected: AsyncStream<SSHError> { get }                     // yields once
    func run(_ command: String, timeout: Duration, limit: Int) async throws(SSHError) -> CommandResult
    func open(_ request: ChannelRequest) async throws(SSHError) -> any SSHChannel   // shell or command, terminal or not
    func ping(timeout: Duration) async -> Bool                          // liveness probe
    func close() async
}

public protocol SSHChannel: Sendable {
    var output: AsyncThrowingStream<Data, any Error> { get }            // pulled: a slow reader slows the program
    var errorOutput: AsyncThrowingStream<Data, any Error> { get }
    func write(_ data: Data) async throws(SSHError)
    func closeInput() async throws(SSHError)
    func resize(_ size: TerminalSize) async throws(SSHError)
    func exitStatus(timeout: Duration) async -> ExitStatus?
    func close() async
}
```

How this differs from the first sketch, and why:

- The server, not the delegate, decides the order of credential questions.
  The SSH library tries `none`, then keys, then keyboard-interactive, then a
  password, each only if the server takes it, and the delegate answers the
  question it is asked. A `nextAttempt` that picked the method would have
  had to second-guess the library.
- Keys cross into the bridge as OpenSSH text for now (`PrivateKeyFile`).
  Milestone M4 replaces that with a key that signs in Swift, which Secure
  Enclave keys need.
- Jump hosts (`route` as a list of endpoints) come with milestone M4.
- `connect` takes the host key types to accept (`hostKeyTypes`). The
  known-hosts store passes the stored key's type; see "Host key
  verification" in section 4.2.
- Output is pulled, not pushed: each piece is read from the server when the
  consumer asks for it, so SSH's own flow control bounds memory under a
  flood of output (scenario 6 in section 10).

Across the C boundary a connection is a conversation of JSON events and
replies, read by a blocking call; channel output is read by a blocking call
that copies into the caller's buffer. There are no callbacks from Go into
Swift. The header `ownterm_bridge.h` has the contract.

### Terminal

Two protocols: the engine that interprets bytes and draws, and the backend
that a terminal is connected to. The backend hides whether bytes come from a
tmux control-mode pane or from a raw PTY channel.

```swift
@MainActor
public protocol TerminalEngine: AnyObject {
    var size: TerminalSize { get }
    func feed(_ bytes: Data)                              // output from the backend
    func reset()
    var selectedText: String? { get }                     // wrapped lines already joined
    var delegate: (any TerminalEngineDelegate)? { get set }
}

@MainActor
public protocol TerminalEngineDelegate: AnyObject {
    func terminal(_ t: any TerminalEngine, send bytes: Data)          // encoded keys, replies
    func terminal(_ t: any TerminalEngine, resizedTo size: TerminalSize)
    func terminal(_ t: any TerminalEngine, requestsClipboardWrite text: String)  // OSC 52
    func terminal(_ t: any TerminalEngine, titleChanged title: String)
}

public protocol TerminalBackend: Sendable {
    var events: AsyncStream<BackendEvent> { get }    // pulled one at a time; for one consumer
    func send(_ bytes: Data) async
    func paste(_ text: String) async                 // backend applies bracketed paste
    func resize(_ size: TerminalSize) async
    func close() async                               // a tmux session keeps running
}

public enum BackendEvent {
    case reset(TerminalSize)     // start the terminal over at this size
    case output(Data)
    case ended(BackendEnd)       // .exited(reason), .closed, .lost(message)
}
```

There is no separate event for history: after a `.reset` the tmux backend
sends the scrollback and the screen as output (section 4.4, step 3), so the
engine needs no second way in. The methods do not throw; a failure arrives
as `.ended(.lost)`, in order with the output before it.

`SessionCore` provides three backends: `TmuxPaneBackend` (control mode),
`PTYBackend` wrapping plain tmux, and `PTYBackend` wrapping a login shell.

### Credentials

```swift
public protocol SigningKey: Sendable {
    var publicKey: SSHPublicKey { get }                   // type and blob, for authorized_keys
    func sign(_ data: Data) async throws -> Data          // may trigger Face ID
}

public protocol KeyStore: Sendable {
    func keys() async throws -> [KeyDescriptor]
    func generate(_ kind: KeyKind, scope: SecretScope, label: String) async throws -> KeyDescriptor
                                                          // .secureEnclaveP256 is thisDevice only
    func importOpenSSH(_ pem: Data, passphrase: String?, label: String) async throws -> KeyDescriptor
    func signingKey(_ id: KeyID) async throws -> any SigningKey
    func delete(_ id: KeyID) async throws
}

public protocol PasswordStore: Sendable {
    func password(for endpoint: Endpoint, user: String) async throws -> String?   // Face ID
    func save(_ password: String, for endpoint: Endpoint, user: String) async throws
    func delete(for endpoint: Endpoint, user: String) async throws
}

public protocol KnownHostsStore: Sendable {
    func check(_ key: HostKey, for endpoint: Endpoint) async -> KnownHostResult   // .match, .unknown, .mismatch(known)
    func trust(_ key: HostKey, for endpoint: Endpoint) async throws
    func forget(_ endpoint: Endpoint) async throws
}

/// Where a secret is kept. Chosen per key; passwords and known hosts follow the sync setting.
public enum SecretScope: Sendable { case thisDevice, allDevices }   // allDevices = iCloud Keychain

/// Shown to the user; implemented in the app layer. The only way a password typed or
/// AutoFilled by the user reaches the SSH layer.
@MainActor
public protocol CredentialPrompter: AnyObject {
    func askPassword(for endpoint: Endpoint, user: String, reason: PromptReason) async -> PasswordEntry?
    func ask(_ challenge: InteractiveChallenge) async -> [String]?
    func confirmNewHostKey(_ key: HostKey, for endpoint: Endpoint) async -> Bool
    func reportChangedHostKey(_ key: HostKey, known: HostKey, for endpoint: Endpoint) async
}
```

### Sync

```swift
/// A record that can be merged. Implemented by Host, Settings and SessionRecord.
public protocol SyncableRecord: Codable, Sendable, Identifiable where ID == UUID {
    var modified: Date { get }
    var deleted: Bool { get }                             // tombstone
}

/// Local source of truth. Pure logic; no CloudKit.
public protocol RecordStore: Sendable {
    func all<R: SyncableRecord>(_ type: R.Type) async throws -> [R]
    func save<R: SyncableRecord>(_ record: R) async throws
    /// Applies a record from another device. Later `modified` wins.
    func merge<R: SyncableRecord>(remote record: R) async throws -> MergeOutcome
    var changes: AsyncStream<RecordChange> { get }        // local edits, for the sync engine to upload
}

public protocol SyncEngine: Sendable {
    var status: AsyncStream<SyncStatus> { get }           // .off, .noAccount, .keychainOff, .syncing, .idle(Date), .failed
    func setEnabled(_ on: Bool) async
    func fetchNow() async                                 // called on foreground
}

/// Sessions the user could continue, from this and other devices.
public protocol SessionDirectory: Sendable {
    func noteAttached(host: UUID, tmuxSession: String) async
    func noteDetached(host: UUID, tmuxSession: String) async
    var resumable: AsyncStream<[SessionRecord]> { get }   // newest first, other devices included
}
```

## 7. Connection state machine

One state machine per open session, owned by `SessionCore`. It is the only
place that reacts to lifecycle and network events.

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> PreparingTransport: user opens host

    PreparingTransport --> TailnetLogin: tailnet node needs login
    TailnetLogin --> PreparingTransport: login completed
    TailnetLogin --> Idle: user cancels
    PreparingTransport --> Connecting: transport ready
    PreparingTransport --> WaitingForNetwork: no network path

    Connecting --> CheckingHostKey: key exchange done
    Connecting --> Backoff: timeout or refused
    CheckingHostKey --> Authenticating: key known, or user accepts new key
    CheckingHostKey --> HostKeyChanged: key differs from stored key
    CheckingHostKey --> Idle: user rejects new key
    HostKeyChanged --> Idle: user dismisses

    Authenticating --> Authenticating: prompt answered, next method
    Authenticating --> ProbingServer: success
    Authenticating --> Idle: user cancels or methods exhausted

    ProbingServer --> Attaching: tmux found, session already named
    ProbingServer --> ChoosingSession: tmux found, user opened the host
    ProbingServer --> Attached: no tmux, plain shell
    ChoosingSession --> Attaching: user picks or creates a session
    ChoosingSession --> Idle: user cancels
    Attaching --> Attached: pane synchronised
    Attaching --> SessionLost: reattach and session is gone

    Attached --> Detaching: app backgrounded past grace period
    Detaching --> Suspended: detached and closed
    Attached --> Verifying: foreground, or network path changed
    Verifying --> Attached: ping answered
    Verifying --> PreparingTransport: ping timed out
    Attached --> PreparingTransport: socket error
    Attached --> Ended: shell or tmux session exits

    Suspended --> PreparingTransport: app foregrounded
    Backoff --> PreparingTransport: delay elapsed, or user retries
    WaitingForNetwork --> PreparingTransport: network path available

    SessionLost --> ChoosingSession: user wants another session
    SessionLost --> Idle: user closes
    Ended --> [*]
```

How each required situation is handled:

| Situation | Handling |
|---|---|
| Background | After a grace period of about 3 seconds in the background, the app takes a background task assertion, detaches the tmux client cleanly, closes the SSH connection, and ends the assertion. A clean detach avoids leaving a stale client on the server. A quick app switch inside the grace period changes nothing. The terminal view keeps its contents for display. |
| Foreground | From `Suspended`: reconnect immediately, with no prompt. The last screen stays visible and dimmed until the pane is synchronised. From `Attached` (the grace period did not elapse, or the detach did not finish): the transport is refreshed and the session is pinged with a 2 second timeout. |
| Process ended in the background | iOS ends the process of a suspended app when it wants the memory, and an app update ends it too; spike S1 met this after about 30 minutes away. The app then starts as a new process with no state machine, no tailnet node and no terminal contents. This is treated as a normal return, not as an error. The app keeps on disk, on this device only, which sessions were open when it went to the background: the host and, with tmux, the session name. (The session record of section 4.6 holds the same pair for the other devices; this list is local and also covers hosts without tmux.) On launch it starts the tailnet node from its stored state, opens each of those sessions and runs the machine from `Idle` with the session's name, with no chooser and no prompt, as "Continue" does. The terminal is filled from tmux by the attach sequence of section 4.4, so no screen contents need to be saved. A host without tmux gets a new shell, as on any reconnect. A session the user closed is removed from the list and is not reopened. |
| Overlapping events | iOS can make the app active for a moment while the device is being locked and suspend it again before a reconnect finishes; the unfinished work then continues when the app next runs, possibly an hour later. Spike S1 met this: a stale recovery restarted the node under a newer one. So every background and foreground event gets a new sequence number, each step of a transition checks after every wait that its number is still the current one, and a step that finds it is not stops without touching the transport. |
| Network change | `NWPathMonitor` reports the change. The transport is refreshed (the tailnet node rebinds). The session is pinged. If the ping fails the machine reconnects. With no path at all it waits in `WaitingForNetwork` without consuming retries. |
| Dead socket | A read or write error, or a failed ping, moves to `PreparingTransport`. Retries use backoff: immediately, 1 s, 2 s, 5 s, then every 10 s while the session is on screen. |
| Expired Tailscale login | The transport reports `needsLogin`. The machine enters `TailnetLogin`, the app presents the sign-in sheet, and on completion the connection continues to the same host. Key expiry within 14 days shows a warning in the host list beforehand. |
| Changed host key | `HostKeyChanged` is terminal for the attempt. The app shows both fingerprints and does not offer "connect anyway". The only way forward is for the user to remove the stored key in the host's settings, then connect again and accept the new key as a first-time key. Automatic reconnects never accept or replace a key. |
| Choosing a session | `ChoosingSession` holds the authenticated connection open while the chooser of section 4.4 is shown. If the app stays in the background past the grace period, or the connection drops, the machine closes the connection and returns to `Idle`: nothing is attached yet, so there is nothing to resume. Creating a session whose name was taken in the meantime shows tmux's error and keeps the chooser open with a fresh list. |
| Missing tmux session | On a reattach the app first runs `tmux has-session`. If the session is gone (for example the server rebooted) it enters `SessionLost`: the old screen and scrollback remain readable and copyable, and the user chooses to pick or create another session, through the chooser, or to close. The app does not silently create a fresh session in place of a lost one. The one exception is a host's default session, which the user asked to have created when missing. |
| tmux not installed | `ProbingServer` goes straight to `Attached` with a plain shell and the notice from section 4.4. On reconnect the user gets a new shell and a visible marker in the scrollback. |
| Resume from another device | Not a separate path. Tapping a session under "Continue", or accepting a Handoff, opens the host with that tmux session name and runs the same machine from `Idle`. If the session no longer exists on the server the result is `SessionLost` with nothing to show, and the stale record is removed. |
| Session attached on two devices | Allowed. tmux serves both clients. The app takes no lock and shows no warning in v1; the window follows the size of the client used most recently (**assumption** about tmux's default `window-size`). |
| Authentication on reconnect | Keys are reused. A Secure Enclave or protected key may show Face ID once per reconnect. A password saved in the app's Keychain is read with Face ID. A password that was typed and not saved is kept in memory for the life of the process only, so a reconnect after the app was terminated asks again. |

All of this is design. How iOS and tsnet actually behave at these edges is
covered by the **assumptions** in sections 4.3 and 4.8 and proven in M1 and
M3.

## 8. Data flow

### Keystrokes

1. Software keyboard text, the accessory bar (Esc, Ctrl, Tab, arrows), or a
   hardware key event arrives at the terminal view in `TerminalUI`.
2. App shortcuts are taken first: Cmd-C copy, Cmd-V paste, Cmd-T new tmux
   window, Cmd-W close, Cmd-1 to Cmd-9 switch window, Cmd-plus and Cmd-minus
   font size, Cmd-F find. Everything else, including all Ctrl and Option
   combinations, goes to the terminal.
3. The engine encodes the key for the terminal's current modes (application
   cursor keys, Kitty keyboard protocol if requested) and hands bytes to its
   delegate.
4. `SessionCore` passes the bytes to the current `TerminalBackend`.
   - Control mode: the bytes become `send-keys -H` commands for the pane,
     hex encoded, on the control channel, 512 bytes to a command. **tested**
     against tmux 3.4: quotes, `$` and bytes that are not ASCII arrive as
     typed.
   - PTY: the bytes are written to the SSH channel unchanged.
5. `BridgeKit` calls the Go bridge, which writes to the SSH channel. The SSH
   connection runs over TCP, either from the device's network stack or from
   the tailnet node's userspace stack.

### Output

1. The Go bridge reads from the SSH channel and calls Swift with a buffer.
   Reads are coalesced: at most one callback per 4 ms or 64 KB, whichever
   comes first.
2. Control mode: `TmuxKit` splits lines, matches command replies, decodes the
   octal escapes of `%output`, and emits bytes for the pane. PTY: bytes pass
   through.
3. `SessionCore` delivers bytes to the engine on the main actor. The engine
   updates its grid and scrollback and marks dirty rows.
4. The view redraws dirty rows on the next display frame.
5. Backpressure: in control mode, tmux's `pause-after` bounds how far the
   client can fall behind. In PTY mode the bridge stops reading from the
   channel while Swift's queue is above a limit, which closes the SSH window.

### Copy

1. Long press starts a selection; drag handles extend it. Dragging past the
   top or bottom edge scrolls the local scrollback. With a hardware keyboard
   and pointer, click-drag and Shift-click work as in other iPad apps.
2. The selection lives in the engine's buffer. In control mode and for plain
   shells that buffer includes scrollback. In plain tmux mode it is the
   visible screen only, and the app says so when the user drags to the top.
3. Copy asks the engine for the selected text. Rows with the wrap flag are
   joined without a line break; trailing spaces are trimmed.
4. The text is written to `UIPasteboard.general`.

### Paste

1. Cmd-V, the edit menu, or the accessory bar's paste button reads
   `UIPasteboard.general`. The system shows its own paste permission prompt
   where applicable; the app uses the system paste control where it can to
   avoid it.
2. If the text contains a newline or control characters and bracketed paste
   is not active in the target, the app shows a preview and asks for
   confirmation.
3. `TerminalBackend.paste` delivers it.
   - Control mode: the text is loaded into a tmux buffer with `set-buffer`,
     in pieces, and pasted with `paste-buffer -p -r -d`. tmux adds
     bracketed-paste markers only if the program in the pane asked for
     them, and `-r` keeps line breaks as they are. A control-mode line
     cannot hold a line break, so control characters travel as octal
     escapes in a double-quoted argument. **tested** against tmux 3.4: a
     text with line breaks, a tab, quotes, `$`, a backslash and letters that
     are not ASCII reaches `cat` byte for byte, and every ASCII character
     from 1 to 127 survives the quoting.
   - PTY: the engine wraps the text in bracketed-paste markers if the mode is
     set, with any embedded end marker removed.

### OSC 52

1. A program on the server emits OSC 52 with base64 text.
2. Control mode and plain shells: the sequence reaches the engine unchanged
   (**tested** for control mode, S2). Plain tmux: tmux forwards it only when
   `set-clipboard` is `on` (**tested**).
3. The engine reports a clipboard write to its delegate. `SessionCore`
   applies the host's policy: allow, ask each time, or deny. The default is
   allow for writes up to 1 MB, with a brief on-screen confirmation that
   something was copied.
4. OSC 52 read requests are always refused. A remote program can never read
   the device clipboard.

## 9. Security model

### What is protected

| Asset | Where it lives | Protection |
|---|---|---|
| SSH private keys (software, "All my devices") | iCloud Keychain | `WhenUnlocked`, synchronisable; end-to-end encrypted by iCloud Keychain; app-level Face ID check before use; never written to files, logs or the pasteboard except by explicit export |
| SSH private keys (software, "This device only") | Keychain | `WhenUnlockedThisDeviceOnly`; optional Face ID or passcode per use, enforced by the Keychain |
| SSH private keys (Secure Enclave) | Secure Enclave | Cannot be exported by anyone, including the app |
| Saved passwords | iCloud Keychain when sync is on, otherwise device Keychain | Synchronisable with an app-level Face ID check; or `WhenUnlockedThisDeviceOnly` with user presence when sync is off |
| Passwords in use | Memory | Held only until authentication ends, or for the process lifetime if the user declined to save and reconnects are needed; never logged |
| Tailscale node key and state | Keychain | `AfterFirstUnlockThisDeviceOnly`; never synchronised |
| Known host keys | iCloud Keychain when sync is on, otherwise device Keychain | Integrity matters more than secrecy; only devices in the user's Keychain circle can change them |
| Terminal contents and scrollback | Memory | Not written to disk in v1; hidden in the app switcher snapshot when the user enables the setting |
| Host list, settings, session records | App container files, mirrored to the user's private CloudKit database | File protection until first unlock; host names, user names and addresses in CloudKit encrypted fields; included in device backups |

### Trust boundaries

- **The server** is trusted with the session but not with the device. It can
  send arbitrary bytes to the terminal.
- **The network** is untrusted. SSH provides confidentiality and integrity;
  host key verification provides server identity.
- **The tailnet** provides reachability and, for Tailscale SSH, identity.
  Tailscale's coordination server distributes peer keys. OwnTerm places the
  same trust in it as the official client does, no more.
- **The Go bridge** runs in the app's process with the app's privileges. It
  is trusted code, but it is given no secrets it does not need: private keys
  stay in Swift and the bridge receives signatures.
- **iCloud** is trusted to the degree the user already trusts it with their
  passwords. Secrets and known host keys use iCloud Keychain, which is
  end-to-end encrypted (**assumption**, section 4.6). Host records use
  CloudKit encrypted fields, which Apple can read unless the user has
  Advanced Data Protection on (**assumption**).
- **The user's other devices** in the same iCloud Keychain circle are
  trusted as much as this one. A synced key is only as safe as the weakest
  of them.
- **Other apps** share only the pasteboard with OwnTerm.

### Threats and mitigations

| # | Threat | Mitigation | Residual risk |
|---|---|---|---|
| T1 | Machine-in-the-middle on first connection | The fingerprint is shown and must be accepted. For tailnet hosts the prompt also shows the tailnet node name the address belongs to. | Users accept prompts without checking. Inherent to trust on first use. |
| T2 | Machine-in-the-middle on a later connection | A changed key blocks the connection with no bypass in the prompt (section 7). Automatic reconnects never accept keys. | A user can still remove the stored key and accept the new one. |
| T3 | Stolen unlocked device | Device-only keys and passwords can require Face ID or passcode per use, enforced by the Keychain. Synced secrets have an app-level Face ID check. Secure Enclave keys cannot be copied off. Optional app lock on launch. | An attacker with the passcode can use everything. The app-level check does not stop an attacker who can read the Keychain directly. tmux sessions may still be open on servers. |
| T4 | Stolen locked device or backup extraction | Device-only secrets do not migrate to backups or other devices. Synced secrets are protected by iCloud Keychain. | Host names and user names are in backups. |
| T5 | Malicious server output | The terminal engine is memory-safe Swift. OSC 52 writes follow a per-host policy with a size cap; OSC 52 reads are refused. Title and other reporting sequences that could echo attacker text back as input are disabled. | Engine bugs. A server can still fill the clipboard when the policy allows. |
| T6 | Malicious pasteboard content | Multi-line or control-character pastes need confirmation when bracketed paste is off. Embedded bracketed-paste end markers are stripped. | A user confirms without reading. |
| T7 | Password capture | Passwords are typed or filled into a system secure field, never into the terminal buffer. They are not logged and not kept after use unless saved. | A compromised server sees any password sent to it. Keys are preferred and the host editor says so. |
| T8 | Key misuse through agent forwarding | Agent forwarding is not implemented in v1. | none |
| T9 | Compromised jump host | Each hop's host key is verified separately and the inner connection is end-to-end encrypted through the hop. | The hop sees connection metadata. |
| T10 | Tailnet node identity theft | Node state is in the Keychain, not in files. Key expiry is left enabled. Sign-out removes the state. | Anyone with the unlocked device is that node until it is removed in the admin console. |
| T11 | Supply chain | Few dependencies, all pinned by version and checksum (`Package.resolved`, `go.sum`). The Go bridge is built from source in CI, not downloaded as a binary. Dependency updates are reviewed changes. | A malicious upstream release that passes review. |
| T12 | Data leaving the device unexpectedly | No analytics, no crash reporting service, no OwnTerm server. Tailscale log upload is compiled out (section 4.3; a traffic check is still due in M1). The only connections are the user's hosts and, when enabled, Tailscale's control and relay servers. | Tailscale's servers learn the device's IP address and when it is online, as with the official client. |
| T13 | Stale tmux client left attached | Clean detach on background (section 7). | If the detach cannot complete, the client stays until the server's SSH timeout. |
| T14 | Apple Account takeover | Synced keys, passwords and known hosts are in iCloud Keychain, which needs an existing trusted device or the device passcode to join. "This device only" keys are unaffected. | An attacker who joins the Keychain circle obtains every synced key and could plant a known host key. Host records in CloudKit are readable with account access alone unless Advanced Data Protection is on. |
| T15 | One of the user's devices is lost or compromised | Synced keys are listed with the hosts that use them, so the user knows what to rotate. Removing the device from the Apple Account stops further sync to it. | Keys already on that device stay usable until removed from each server's `authorized_keys`. Sync makes this exposure wider than with per-device keys. |
| T16 | A bad record spreads through sync | Records are validated on merge. A synced known host key that differs from what a server presents blocks the connection; it never replaces trust silently. Key deletion needs confirmation. | An accidental host deletion propagates; recovery is re-entry. |

### Out of scope for the threat model

A jailbroken or otherwise compromised device; a malicious tailnet
administrator; a user who deliberately exports keys; attacks on tmux or sshd
themselves.

### Security-relevant defaults

| Setting | Default |
|---|---|
| iCloud sync | On when iCloud and iCloud Keychain are available; one switch in Settings |
| New key type | Ed25519 in iCloud Keychain ("All my devices") when sync is on; Secure Enclave P-256 when sync is off. The choice is shown at creation. |
| Require Face ID to use a key | On for Secure Enclave keys and for synced keys (app-level check); off for imported device-only keys until the user enables it |
| Unknown host key | Ask |
| Changed host key | Block |
| OSC 52 write | Allow, with on-screen notice |
| OSC 52 read | Always refused; no setting |
| Save password | Off; offered once after a successful login |
| Agent forwarding | Not available |

### Privacy and compliance

- App Store privacy label: "Data Not Collected", which holds only while
  assumption A7 and the log-upload switch hold. Data in the user's own
  iCloud is not collected by the developer under Apple's definition, which
  is about data the developer can access
  ([App privacy details](https://developer.apple.com/app-store/app-privacy-details/), **verified**;
  applying it to this case is an inference).
- Export compliance: the app uses standard encryption that the OS does not
  provide (section 4.8). For that case, and with France excluded, App Store
  Connect's encryption questions ask for no documents, and
  `ITSAppUsesNonExemptEncryption` is `false` as Apple's result directs
  ([RELEASING.md](RELEASING.md#export-compliance)). The US
  self-classification report of section 4.8 is a separate matter and is
  not filed through App Store Connect.
- Availability: France is excluded because it requires its own encryption
  declaration. Before release the country list is checked once more, and
  any other country or region that needs an extra filing, licence or local
  representative is excluded too (assumption A11). Which those are beyond
  France is an open question in section 13.
- A licence notices screen lists every dependency, generated from
  `Package.resolved` and `go.sum` at build time.

## 10. Testing strategy

### Layers

| Layer | What it covers | Where it runs | Needs |
|---|---|---|---|
| Unit | Record merge rules (later edit wins, tombstones, out-of-order arrival, key arriving after its host), `TmuxKit` parser (escapes, partial lines, interleaved replies and notifications), state machine transitions with fake transport and clock, reconnect policy, known-hosts logic, key and signature encoding, paste sanitising | Linux and macOS, `swift test` | nothing |
| Bridge | Go bridge against a real `sshd`: every auth method, host key callback, jump host, keepalive, forced disconnect | Linux, `go test` with containers | Docker |
| Integration | `SessionCore` + `TmuxKit` + bridge against containerised `sshd` and tmux: attach, history sync, reattach, lost session, no tmux, old tmux | Linux and macOS | Docker |
| Terminal | Engine adapter: wrapped-line copy, OSC 52 delegate, bracketed paste, history from a snapshot, against recorded byte streams | macOS, iOS simulator | Xcode |
| UI | Launch, host editing, connect to a container, type, select, copy, paste; password sheet | iOS simulator, XCUITest | Xcode, Docker on the CI host |
| Sync | `SyncKit` against a fake CloudKit database: upload, fetch, conflict, account change, zone reset | macOS, `swift test` | nothing |
| Device | Suspend and resume, network switch, Tailscale, AutoFill, Secure Enclave, memory, iCloud sync and resume across two devices | Physical iPhone and iPad | manual checklist |

### Containerised SSH and tmux servers

Images are defined in the repository under `Tests/Servers/` and started with
Docker Compose. Tests find them through environment variables, and skip with
a clear message if the variables are absent.

| Image | Purpose |
|---|---|
| `sshd-tmux-current` | Debian stable with current tmux; public key, password and keyboard-interactive auth enabled |
| `sshd-tmux-3.2` | Ubuntu 22.04 with tmux 3.2a: the oldest version that gets control mode |
| `sshd-tmux-old` | tmux below 3.2: must fall back to plain mode |
| `sshd-no-tmux` | No tmux installed: must fall back to a plain shell |
| `sshd-2fa` | PAM with a fixed one-time code, to exercise multi-prompt keyboard-interactive |
| `sshd-rsa-only` | Accepts only RSA user keys with `rsa-sha2-*` |
| `sshd-jump` + `sshd-inner` | Inner host reachable only through the jump host's network |

Scenarios automated against these images:

1. Connect, accept host key, authenticate with each method.
2. Restart a container with a new host key; expect `HostKeyChanged` and no
   connection.
3. Attach in control mode; write 5,000 lines including wrapped, wide and
   coloured text; compare the client's reconstructed buffer with
   `capture-pane` output from the server.
4. Kill the TCP connection from outside (`tcpkill`, or pausing the
   container); expect reconnect and an identical screen.
5. Kill the tmux server between connections; expect `SessionLost`.
6. Flood output (`yes`) for 10 seconds; expect bounded memory and a
   responsive command channel.
7. Copy path: program emits OSC 52; expect a clipboard write request with the
   right text. Paste path: bracketed and unbracketed targets.
8. Jump host: connect to `sshd-inner`; expect two host key checks.
9. Session chooser: with no tmux server, expect an empty list; create a
   session with a generated name and one with a typed name; create a third
   outside the app with a name containing a space; expect all three listed
   with their window counts; attach to the third; expect an error, not an
   attach, on creating a name that exists.

The tmux spike in Appendix A is the seed for scenario 3.

### Tailscale

Automated: the bridge's tailnet code is tested on Linux against a
self-hosted control server (Headscale) in a container, with two nodes, one of
which runs `sshd`. This covers login state changes, dialling by MagicDNS
name, key expiry (forced from the control server), and state store
round-trips. That Headscale behaves like Tailscale's control plane for these
cases is an **assumption**.

Not automatable: iOS suspend and resume, real NAT traversal, and the
interactive login sheet. These are on the device checklist.

### Device checklist

Run before each TestFlight build, on the oldest supported iPhone and one
iPad:

1. Spike S1's suspend cases (10 seconds, 5 minutes, 1 hour; Wi-Fi to
   cellular), for a tailnet host and a public host.
2. Spike S2's selection script.
3. Spike S3's AutoFill steps.
4. Secure Enclave key: generate, authorise on a server, connect, reconnect.
5. Hardware keyboard: every shortcut in section 8, plus Ctrl, Option and
   Esc behaviour in vim and a shell.
6. Memory after one hour attached with Tailscale on.
7. Cross-device resume: with a tmux session open on iPhone, lock it, open
   the iPad, tap the session under "Continue", and confirm the same session
   and scrollback appear with no host key or credential prompt other than
   Face ID. Repeat for a tailnet host and a public host, and with Handoff.
8. Sync edge cases from spike S4: iCloud Keychain off on one device, signed
   out of iCloud, edit the same host on both devices while one is offline,
   delete a host on one device.

Real iCloud sync cannot run in CI: it needs signed-in devices. CI covers the
merge rules and the `SyncKit` adapter against a fake; the two-device cases
above are manual.

### Continuous integration

GitHub Actions. A Linux job runs the unit, bridge and integration layers
with Docker on every pull request. A macOS job builds the bridge xcframework
and the app and runs the terminal and UI layers on a simulator. Device tests
are manual. The Linux job, the bridge tests on macOS and an unsigned simulator build of
the app exist since M0 and M1; the terminal and UI layers join with the milestones that
add them. Xcode Cloud builds the TestFlight archives ([RELEASING.md](RELEASING.md)).
A change that touches only documentation (Markdown files, `docs/`, `LICENSE`) starts no
run.

## 11. v1 scope

### In scope

| Area | v1 includes |
|---|---|
| Hosts | Add, edit, delete, reorder. Per host: name, address, port, user, transport (direct or tailnet), key or password, one optional jump host, optional default tmux session, tmux mode override |
| Connection | Direct TCP and tailnet. Automatic reconnect and reattach as in section 7 |
| Authentication | Public key (Secure Enclave P-256, Ed25519, imported RSA and ECDSA), password, keyboard-interactive, Tailscale SSH including check mode |
| Host keys | Trust on first use with prompt, hard block on change, per-host forget |
| tmux | Session chooser on opening a host: attach to an existing session, or create one with a typed or generated name. Control mode with windows as tabs, one pane visible at a time with a pane switcher, history sync on attach, flow control. Plain-mode and no-tmux fallbacks |
| Terminal | xterm-256color and true colour, scrollback, resize, font size, a small set of themes, light and dark. The default theme uses the Monokai Pro palette, as the project owner chose; the app icon and accent colours follow it |
| Copy and paste | Touch and pointer selection across scrollback, wrapped-line joining, bracketed paste, paste confirmation, OSC 52 write |
| Keyboard | Accessory bar (Esc, Ctrl, Tab, arrows, paste), hardware keyboard with the shortcuts in section 8 |
| Tailscale | Sign in and out, status, key expiry warning, dial by MagicDNS name, one tailnet at a time |
| Passwords | Password sheet with AutoFill, optional save to the app's Keychain |
| Keys | Generate (synced Ed25519 or device-only Secure Enclave), import from pasteboard or Files, show and copy public key, add the public key to a connected host's `authorized_keys`, delete |
| iCloud sync | Hosts, settings, session records, software keys, saved passwords and known host keys sync between the user's devices. One switch; per-key "this device only" choice; status and account state shown in Settings |
| Resume on another device | "Continue" list of tmux sessions last active on other devices; Handoff from a foreground session |
| Devices | iPhone and iPad, all orientations, iPad multitasking sizes, one session window per scene |
| Other | Licence notices, optional app lock, VoiceOver labels on all non-terminal UI |

### Out of scope for v1

| Not in v1 | Note |
|---|---|
| Sync beyond what section 4.6 lists | No sync of scrollback, open tabs, fonts or themes; no sharing with other people; no field-level merge; no sync history or undo |
| Moving a live connection between devices | Resume means a new connection attaching to the same tmux session |
| Session locking or presence between devices | Two devices may attach at once |
| Mac app | Sync is between iPhone and iPad only |
| Writing to or reading from Apple Passwords | Not possible for arbitrary hosts (section 4.5) |
| Mosh, Eternal Terminal | tmux plus reconnect covers the need |
| SFTP, SCP, file browser | |
| Port forwarding (local, remote, dynamic) | The SSH library supports it; no UI in v1 |
| Agent forwarding | Also a security decision (T8) |
| More than one jump host per connection | |
| FIDO security-key (`sk-`) keys, OpenSSH certificates | The library supports both; no UI in v1 |
| Native rendering of tmux split layouts | One pane at a time in v1 |
| Renaming and killing tmux sessions from the app | The chooser lists, attaches and creates |
| Multiple tailnets, exit nodes, subnet-router settings, Taildrop, Funnel | Subnet routes advertised to the node may work but are untested |
| Headscale and other custom control servers | Hidden setting at most; unsupported |
| Background connections, notifications on output, Live Activities | Excluded by constraint C2 |
| Snippets, macros, command palette, automation, Shortcuts actions | |
| Session recording, writing scrollback to disk | |
| Sixel, Kitty and iTerm2 inline images | |
| Custom fonts and theme import | |
| Telnet, serial, local shell | |
| Mac Catalyst, visionOS, watchOS, widgets | |
| Import of `~/.ssh/config`, `known_hosts`; export of hosts | Import of keys only |
| Localisation | English only |
| Accounts, subscriptions, in-app purchase | Business model undecided (A8) |

## 12. Milestones

Ordered so that the parts most likely to invalidate the plan are proven
first. Each milestone ends with its acceptance criteria met on a physical
device unless stated. No dates are given; M1 and M2 decide whether the rest
of the plan stands.

### M0. Skeleton

Done.

Repository layout from section 5, empty packages, Go module, build script
for the bridge xcframework, CI with the Linux job, container images for
`sshd-tmux-current` and `sshd-no-tmux`.

Accepted when: a pull request runs `swift test` and `go test` in CI and a
trivial bridge function is called from a Swift test on macOS.

### M1. Go bridge on a device: Tailscale and SSH

The highest-risk milestone. Builds spike S1 into the first real version of
the bridge.

Accepted when:

- All pass criteria of spike S1 are met and the measurements are recorded in
  this document.
- A test app connects over the tailnet by MagicDNS name and over direct TCP,
  authenticates with a key and with a password, and streams a PTY.
- Node state is stored in the Keychain and survives an app relaunch without
  a new sign-in.
- Throughput: `cat` of a 50 MB file reaches the Swift callback at 10 MB/s or
  more on the oldest supported iPhone.
- Tailscale log upload is confirmed off by inspecting traffic.
- Spikes S3 (AutoFill) and S4 (iCloud sync between two devices) have been
  run and their results recorded. Both are independent of the bridge and
  take about a day each, so they are done here to remove the unknowns
  early. If S4 fails, section 4.6 is revised before M4 starts.

State on 2 January 2027:

- S1 is closed: its fail case occurred in no run. After 1 hour 17 minutes
  suspended and a change from Wi-Fi to cellular the node recovered without
  a restart in 1.9 seconds. One long suspend ended with the app's process
  gone, which section 7 now handles as a return path of its own. A cold
  start on cellular took 3.2 seconds to `Running` and 5.2 seconds to a
  dial through the tailnet (Appendix A).
- The SSH client is built: the bridge connects, asks the app about the host
  key and the credentials, and runs shells and commands; `BridgeKit`
  implements the protocols of section 6 on it. Tested against `sshd` in
  containers, with a key and a password, and in the iOS simulator through
  the app's "M1: SSH session" screen.
- On an iPhone (builds 5 and 6), through the tailnet to a Mac: the
  password login and the shell work, the test screen added its key to the
  server as `ssh-copy-id` does, and the next login used the key with no
  password. The probe finds tmux 3.8a from Homebrew and lists its sessions.
  On build 7 the shell shows a command once, quotes and hyphens arrive as
  typed (`echo "a b" -- 'c'` prints `a b -- c`), and Esc leaves `vi`.
  Not yet run there: a direct connection.
- Throughput from a container's `sshd` to Swift: about 600 MB/s on a Mac
  and 133 MB/s in the iOS simulator (debug build). On the iPhone, through
  the tailnet: 10.8 MB/s (50 MB in 4.62 s), just above the criterion. The
  figure over a direct connection, which leaves the tailnet out, is open.
- Still open: node state in the Keychain, the traffic check that log upload
  is off, the rest of S3, and S4.
- Put off by the owner on 2 January, so that M2 can start: the direct
  connection and the throughput over it, and the rest of S3. They need the
  phone on the server's own network, or more entries in Passwords, and do
  not hold M2.

If it fails: fall back to libtailscale with libssh2 (sections 4.2 and 4.3),
or, if tsnet itself cannot recover from suspend, restart the node on every
foreground and measure the delay.

### M2. Terminal, tmux control mode, copy and paste

Accepted when:

- Integration scenarios 3, 6, 7 and 9 in section 10 pass in CI.
- Spike S2's device steps pass: selection from the screen into scrollback,
  copy, and byte-exact paste.
- vim, htop and a shell with a long wrapped command line survive detach and
  reattach with the correct screen and modes.
- The assumptions in section 4.4 and section 8 about `tmux -C new-session`
  and `attach-session`, the session list and session names, `send-keys -H`
  and `paste-buffer -p` are each replaced by a test.
- Plain-mode and no-tmux fallbacks are selected automatically against the
  matching containers.

If it fails on selection quality: fix in a SwiftTerm fork or subclass first;
switch to libghostty-vt only if that is not enough. If it fails on control
mode: ship plain mode only (section 4.4 fallback).

State on 2 January 2027:

- The control-mode client is built in `TmuxKit`: the parser, the client
  that matches replies to commands, the probe with the session list, the
  rules and the generator for session names, and the commands for size,
  keys, paste, capture and flow control. Tested against tmux 3.4 in the
  containers over real SSH channels, which replaced the assumptions of the
  fourth criterion above. One assumption fell: tmux has to run on a PTY
  (`-CC`), not on plain pipes (section 4.4, step 2). One fault of tmux 3.4
  was found and is guarded against (section 4.4, step 5).
- The app's "M1: SSH session" screen can run control mode once on a server
  ("Test tmux control mode"). Run in the simulator against tmux 3.4, and
  on an iPhone (build 7) through the tailnet, on cellular, against tmux
  3.8a from Homebrew on a Mac: the session was created after 1.4 seconds,
  the typed command's output arrived, the capture showed it, and the
  client ended with tmux's `%exit`, 3.9 seconds in all. So the protocol
  holds on the newest tmux and on macOS. Not yet run against tmux 3.2, the
  oldest the app supports.
- The terminal backends are built in `SessionCore`: `TmuxPaneBackend`,
  which attaches to a session and keeps a terminal in step with one pane
  (section 4.4, step 3), and `PTYBackend` for plain tmux and a login
  shell. The tests feed the backend's events to SwiftTerm's engine without
  a view, on macOS and on Linux, and compare what it shows with what tmux
  says the pane shows: rows, cursor, alternate screen and cursor-key mode.
  Against tmux 3.4 in the container, a second terminal that attaches gets
  a shell's screen with its history and a line wrapped over three rows,
  vim (and the shell's screen again after `:q`), and htop; a change of
  size, a pause under `yes`, the session's end and a detach are covered.
  That is the third criterion above for the engine; on a device it waits
  for the view.
- The terminal is on screen. `TerminalUI` wraps SwiftTerm's view
  (`TerminalSurface`) and joins it to a backend (`TerminalController`):
  the view's size starts the connection, the backend's events go to the
  view in order, and typing, paste and size changes go back in order. When
  a tmux pane has another size than the view, because a second client is
  attached, the terminal takes the pane's size. A program's clipboard
  write (OSC 52) goes to the pasteboard, up to 1 MB, and the screen says
  so; a program can never read the pasteboard. The theme is Monokai Pro.
- The session chooser is the Terminal section of the "M1: SSH session"
  screen, first on the screen once connected: the server's tmux sessions
  with their windows, whether another client is attached and when they
  were last used; a field for a new session with a generated name as the
  suggestion; and a login shell. The backend is chosen from the probe:
  control mode for tmux 3.2 and later, tmux drawing its own screen for an
  older one, a login shell when there is no tmux or the user asks for
  one. The last two say on screen what they cannot do. Detach leaves the
  session running and brings the chooser back with a fresh list.
- Run in the simulator against tmux 3.4 in the container: a new session,
  typing, colours, attaching again to a session with `vi` open, and a
  login shell. `PTYBackend` is tested over SSH for a login shell (typing,
  a new size, a marked paste, exit) and for tmux without control mode
  (its own screen, detach, attach again, the session's end). Not yet run
  on a device.
- The key bar above the keyboard is the app's own (`TerminalKeyBar`):
  Escape, Control and Tab with the symbols of a Mac's keyboard, the four
  arrows, which repeat while held, the system's paste control, `~ | / -`,
  and a key that hides the keyboard. Control holds for the next key typed
  and lights up meanwhile. The row scrolls sideways on a phone. The paste
  control reads the clipboard without iOS asking, because the tap is the
  permission. The view is kept at a whole number of rows: with part of a
  row left over, SwiftTerm puts the last row under the keyboard. Seen in
  the simulator: the bar, Control with a typed `c` ending `sleep`; the
  paste key cannot be tapped there.
- Not started: confirmation before a paste with line breaks, links,
  hardware-keyboard shortcuts, selection and copy (S2's device steps),
  and tests that pick the fallbacks against the no-tmux and old-tmux
  containers. There is no container with a tmux older than 3.2 yet.

### M3. Connection state machine

Accepted when:

- Every transition in section 7 has a unit test with fake transport and
  clock.
- Integration scenarios 2, 4 and 5 pass in CI.
- On a device: after 1 hour suspended and a Wi-Fi to cellular switch, the
  same tmux session is shown within 5 seconds of foregrounding with no user
  input, for a tailnet host and a public host, 10 times out of 10.
- On a device: after the app's process was ended in the background (closed
  in the app switcher, and once by iOS itself), opening the app shows the
  same tmux session with no user input, within 5 seconds for a public
  host and within 10 seconds for a tailnet host. The node has to start
  first: S1 measured 5.2 seconds from a cold start to a dial through the
  tailnet on cellular, before SSH and the attach. The app starts the node
  as early in its launch as it can, and not when the session's screen
  appears.
- With the Tailscale key expired (forced in the admin console), the app
  shows the sign-in sheet and then continues to the host.

### M4. Credentials

Accepted when:

- Secure Enclave and Ed25519 keys can be generated, the latter in either
  scope (this device, or iCloud Keychain); RSA, ECDSA and Ed25519
  keys can be imported; each authenticates against the matching container.
- Keyboard-interactive with two prompts passes against `sshd-2fa`.
- Known-hosts behaviour matches section 7, including the changed-key block.
- The password sheet works with AutoFill as recorded in S3, and the optional
  Keychain save works with Face ID.
- A key can be added to a host the app is logged in to, as `ssh-copy-id`
  does, and then authenticates. The command is `Core.AuthorizedKeyInstall`,
  built and tested in M1 for the test screen.
- One jump host works with separate host key checks.

### M5. iCloud sync and resume on another device

Record store with merge rules, `SyncKit`, synchronisable Keychain items,
session records, the "Continue" list and Handoff.

Accepted when:

- Merge rules and the `SyncKit` adapter pass their unit tests in CI.
- Device checklist items 7 and 8 in section 10 pass: a session started on
  iPhone is resumed on iPad with only Face ID, 10 times out of 10, for a
  tailnet host and a public host; the edge cases behave as section 4.6
  states.
- A host, its key and its known host key created on one device are usable
  on the other within 30 seconds of foregrounding it.
- Turning sync off, signing out of iCloud, and switching Apple Account each
  leave local data intact.
- The assumptions in section 4.6 about access control on synchronisable
  items, remote-change notifications and the background mode are each
  replaced by a recorded result.

If it fails on Keychain sync timing or reliability: keep CloudKit for hosts
and move keys with a one-time device-to-device transfer (QR code), which is
new design work. If `CKSyncEngine` is the problem: use the
`NSUbiquitousKeyValueStore` fallback.

### M6. App

Host list and editor, session chooser, settings, sync status, Tailscale screen, key
management, iPad layouts, accessory bar, hardware shortcuts, themes, app lock, licence
notices, VoiceOver labels.

Accepted when: every item in the v1 scope table is usable, the UI test
suite passes on iPhone and iPad simulators, and the device checklist in
section 10 passes.

### M7. Release

Accepted when: the standard export compliance documentation is filed; the
country list excludes France and any other country found to need extra
filings; the privacy label is set; Tailscale has been asked about naming; a TestFlight build has been
used daily by the developer on an iPhone and an iPad for two weeks with no
lost session and no sync fault; the build is
approved by App Review.

## 13. Risks and open questions

### Risks

| # | Risk | Likelihood | Impact | Response |
|---|---|---|---|---|
| R1 | The embedded Tailscale node does not recover cleanly after iOS suspends the app, or uses too much memory | Medium | High: goals 1 and 3 together | M1 first. Fallback: restart the node on foreground; accept a slower reconnect. |
| R2 | The tmux control-mode client is larger or more fragile than estimated (alternate screen restore, modes, flow control) | Medium | High: goal 2 | Pure Swift package tested against real tmux in CI from the start. Fallback: plain mode only. The protocol client is built and tested against tmux 3.4 only; what tmux 3.2 and 3.8 (Homebrew) do differently is not known yet, and the app's control-mode test screen is the first check on them. tmux 3.4 has a fault that silences a client under flow control (section 4.4, step 5); the client detects it and the session layer is to attach again. |
| R3 | SwiftTerm's touch selection is not good enough and needs substantial rework | Medium | Medium to high: goal 2 | Budget for it in M2. Fallback: libghostty-vt with an own renderer. |
| R4 | The custom Go bridge becomes a maintenance burden: tsnet has no API stability promise, and Go on iOS is a second toolchain | Medium | Medium | Keep the C API narrow, pin versions, upgrade deliberately, test on Linux in CI. |
| R5 | App Review objects (embedded networking stack, encryption, use of the Tailscale name) | Low to medium | High | Precedent appears to exist (**assumption**). No background modes, no VPN entitlement. Ask Tailscale about naming before submission. |
| R6 | AutoFill for arbitrary hosts is clumsier in practice than the documentation suggests | Medium | Low to medium: goal 4 | S3 early. The app's own Keychain save makes repeat connections one Face ID. |
| R7 | Binary size near or above expectations from the Go archive | Medium | Low | Measure in M1; strip unused tsnet features with build tags. |
| R8 | Users with tmux older than 3.2 get a visibly weaker product | Low | Low | Clear in-app explanation; current distributions all ship 3.2 or later except RHEL 8. |
| R9 | Solo developer: a single person owns Swift, Go, a protocol client, sync and release work | High | Medium | Small v1, milestones that each leave something usable, no date commitments before M2. |
| R10 | iCloud sync is unreliable or slow in practice: Keychain items arrive late, records and keys arrive out of order, account edge cases lose data | Medium | High for the resume goal; medium otherwise | S4 early. Local files stay the source of truth. Fallbacks in M5. |
| R11 | Synced private keys widen the damage from one lost device or a compromised Apple Account | Low | High | Per-key "this device only" choice, rotation guidance, threats T14 and T15. |
| R12 | Adding sync and resume grows v1 by a full milestone | High | Medium | Accepted by the project owner's decision; M5 is placed after the core is proven so it cannot delay M1 to M3. |

### Open questions

Questions the plan cannot answer without a device or an outside party:

1. Does a tsnet node resume after a long suspend with a rebind, or does it
   need a restart? How long does each take? Answered by S1: after 1 hour
   17 minutes and a change of network it resumed without a restart, once
   the app named the current interface, in 1.9 seconds; a restart takes
   about 3 seconds to reach `Running`. A cold start takes 3.2 seconds to
   `Running` and 5.2 seconds to a dial, on cellular.
2. How much memory and download size does the bridge add? (M1)
3. Does the Passwords app accept a bare host name, a MagicDNS short name and
   an IP address as an entry's website, and how many taps does a fill take?
   (S3)
4. Is SwiftTerm's Metal renderer fast enough on the oldest supported iPhone,
   and does selection auto-scroll work well? (M2)
5. Does Tailscale permit "Tailscale" in the app's description, and on what
   terms? Does an embedded node count against a tailnet's device limit?
   (ask Tailscale)
6. Which switch reliably disables tsnet log upload in an embedded build?
   Answered from the source: the build tag `ts_omit_logtail` (section 4.3).
   Inspecting the traffic of a device build is still due in M1.
7. Besides France, which countries or regions need an extra filing,
   licence or local representative for an app like this? The rule is
   decided (exclude them); the list is not yet checked. (M7)
8. How quickly and reliably do synchronisable Keychain items reach a second
   device, and can they carry access control? (S4)

### Decisions made by the project owner

All decisions this plan asked for are made. None is open.

| Decision | Section |
|---|---|
| Go is accepted as a second language, with a project-owned bridge for SSH and Tailscale | 4.2, 4.3 |
| tmux control mode is the primary integration, showing one pane at a time in v1 | 4.4 |
| With sync on, new keys default to Ed25519 in iCloud Keychain; Secure Enclave is the "this device only" choice | 4.6 |
| The app stays open source under MIT | assumption A1 |
| Minimum OS is iOS 27 and iPadOS 27 | 4.7 |
| iCloud sync is in v1, so that a session started on iPhone can be resumed on iPad | 4.6 |
| Any country or region that adds requirements is dropped from the release | assumption A11 |

These settle direction, not feasibility. The fallbacks in section 4 still
apply if milestones M1, M2 or M5 disprove a choice.

## Appendix A: Spikes

### S1. Embedded Tailscale node on a physical device: run

The spike is built: the bridge holds a `tsnet` node and a banner reader, and
the app has a screen that drives them and logs what the steps below ask for.
[SPIKES.md](SPIKES.md) says how to run it.

First run, 1 January 2027, on an iPhone Air with TestFlight build 0.1.0 (1):

- Sign-in completed inside the app, and the app closed the sheet when the
  node reached `Running`. This pass criterion is met.
- The node joined the tailnet as its own device and listed the other
  devices. App memory was 48 MB with the node idle.
- The node reports a health warning, "getting OS base config is not
  supported": tsnet cannot read the system's DNS settings on iOS. It is
  expected and the real implementation should not show it to the user.
- After the app was closed and opened again, the node reached `Running`
  with no new sign-in. App memory was 36 MB on a fresh start.
- The SSH banner of a Mac in the tailnet was read by its MagicDNS short
  name, with the phone's Tailscale app showing as offline: connected in
  625 ms, banner after 827 ms. These two pass criteria are met.
- Suspended for 4 minutes 13 seconds on the same Wi-Fi: a rebind took
  20 ms and the dial succeeded 544 ms after the app became active. Met.
- Suspended for 47 seconds with a change from Wi-Fi to cellular: the dial
  after a rebind timed out at 5 seconds, and it succeeded only after a node
  restart, 10.7 seconds after the app became active. The 5-second criterion
  is **not met**. No new sign-in was needed, so it is not the spike's fail
  case. The restart itself took about 3 seconds to reach `Running`.
- Cause, from tsnet's source: the build tested only rebound the sockets.
  It did not tell the node which interface is current, which tsnet needs
  on Apple systems, and did not re-STUN. The recovery procedure in section
  4.3 now does both.
- The same case with that procedure (build 0.1.0 (2)), suspended for
  1 minute 43 seconds with a change from Wi-Fi to cellular: the app told
  the node of `pdp_ip0`, the node's default interface went from `en0` to
  `pdp_ip0` in 18 ms, and the dial succeeded without a node restart
  1.45 seconds after the app became active. The criterion is met.
- Suspended for 1 hour 3 minutes (build 0.1.0 (2)), returning on cellular:
  the dial succeeded 4.9 seconds after the app became active, after a node
  restart that took about 3 seconds to reach `Running`, and with no new
  sign-in. So the spike's fail case did not occur after an hour.
- That run does **not** show whether the restart was needed. The log has
  two `RESULT` lines written in the same second, one for "0s away" and one
  for "1h 3m away", and the second run's dial failed after 24 ms with
  "tailnet node is not started". Read from the visible lines (the earlier
  ones were not captured): as the phone was locked, iOS made the app active
  again for a moment, the spike began a recovery, and iOS suspended the app
  in the middle of it. An hour later that stale recovery carried on, found
  its old dial had failed and stopped the node, just as the recovery for
  the real return was dialling.
- Fixed in build 0.1.0 (3): a move to the background, or a newer return to
  the foreground, makes a recovery that is under way stop at its next step,
  before it can restart the node. The same rule is now in section 6.
- The long suspend again, 2 January 2027, with build 0.1.0 (5): after about
  30 minutes away the screen opened in its initial state, on cellular, with
  the node `Stopped`, an empty log and 26 MB of app memory. The app's
  process had been ended while it was suspended. There was no node left to
  recover, so the run has no `RESULT` line.
- What ended the process is not known. iOS ends suspended apps when it
  wants their memory. Build 0.1.0 (6) also became available on TestFlight
  about three minutes before the return, and an update ends the process
  too. The screen of that build did not record which build had been running.
- What the run shows either way: after a long time away the app may return
  as a new process, and then nothing of the node or the session is left in
  memory. The recovery of section 4.3 does not cover this. The return path
  is now a row of section 7 and a criterion of M3.
- The long suspend once more, the same day, with build 0.1.0 (6) or (7)
  (the screenshot does not show which): suspended for 1 hour 17 minutes
  33 seconds with a change from Wi-Fi to cellular, and the process
  survived. The app told the node of `pdp_ip0`, the node's default
  interface went from `en0` to `pdp_ip0` in 15 ms, and the dial through the
  tailnet succeeded **without a node restart**, 1.92 seconds after the app
  became active. App memory was 47 MB. The criterion is met, and this is
  the case goal 1 names: an hour away and a changed network.
- So after an hour the procedure of section 4.3 recovers the node without a
  restart when the process survives. The restart stays as the fallback for
  a failed dial; it took 4.9 seconds in the first long run.
- The spike's fail case, a node that cannot recover or that needs a new
  sign-in, did not occur in any run. S1 is closed.
- Cold start, the same day, with build 0.1.0 (7) on cellular: the app was
  closed in the app switcher with the node running and opened again. The
  screen started the node from its stored state: `Running` with no new
  sign-in 3.2 seconds after the screen opened, and the dial through the
  tailnet succeeded at 5.2 seconds. App memory was 38 MB. The screen
  measures this whenever it opens in a new process and the node was
  running before; it also says how the last process ended and whether the
  build changed.
- So a return to a process that is gone costs a tailnet host about
  3 seconds more than a return to a suspended one (1.9 seconds to the dial
  in the run above), all of it the node's start. It is over the 5 seconds
  of the suspend criterion before SSH has begun, which is why M3 gives
  this return its own target.

What has been checked without a device, with tsnet 1.106.8:

- On macOS, a new node starts, offers its sign-in address about 1.4 seconds
  later, refuses a dial at once while signed out, and rebinds and stops
  cleanly (`TestTailnetLive`, run by hand with `OWNTERM_TAILNET_LIVE=1`).
- In the iOS simulator, the app starts the node and reaches `NeedsLogin`,
  at about 39 MB of app memory. Nothing was signed in, so no dial through a
  tailnet, no sign-in sheet and no suspend case has been exercised.
- Sizes are in the Binary size row of section 4.3.

Steps:

1. Build a Go archive for iOS containing `tsnet` and a function that dials
   `host:22` and returns the server's SSH banner line. Follow the build
   settings in libtailscale's `Makefile`.
2. Minimal app: start the node, show the auth URL in
   `ASWebAuthenticationSession`, sign in, then dial a tailnet host by its
   MagicDNS short name.
3. Record app memory (Xcode memory gauge) idle and while connected, and the
   size the archive adds to a release build.
4. Suspend test: background the app for 10 seconds, 5 minutes and 1 hour
   with the device locked; then foreground and dial again. Repeat after
   switching between Wi-Fi and cellular while suspended.
5. Uninstall the Tailscale app and remove any VPN profile; repeat step 2.

Pass criteria:

- Sign-in completes inside the app and the sheet can be dismissed
  automatically when the node reaches `Running`.
- The SSH banner is read over a MagicDNS name with no Tailscale app
  installed.
- After each suspend case, a new dial succeeds within 5 seconds of
  foregrounding, using rebind or, failing that, a node restart. Record which
  was needed.
- Memory stays under 150 MB on the oldest supported iPhone. Added download
  size is under 25 MB.

Fail: any case needs the user to sign in again, or a dial cannot succeed
without relaunching the app.

### S2. Selection and copy across tmux scrollback: partly run

What was run: scripts against tmux 3.4 on Linux, driving a plain-mode client
through a pseudo-terminal and a control-mode client through pipes, and
inspecting the bytes. The pane was 40 columns by 10 rows with 200 numbered
lines and one 100-character line in history. The scripts are not in the
repository.

| # | Observation | Result |
|---|---|---|
| 1 | Plain attach switches the outer terminal to the alternate screen | yes |
| 2 | Plain attach delivers history | no: 7 of 200 lines, the visible ones |
| 3 | Plain mode, full-width pane: a 100-character line is sent unbroken | yes, on first print and on attach redraw |
| 4 | Plain mode, pane split to 19 columns: the same line | sent as separate rows with `CR LF` between them |
| 5 | Plain mode: tmux copy-mode selection of the wrapped line, with `set-clipboard on` | OSC 52 reached the outer terminal; the line was joined |
| 6 | Plain mode: OSC 52 emitted by a program in the pane, with `set-clipboard on` | forwarded |
| 7 | Plain mode: tmux enables bracketed paste on the outer terminal | yes |
| 8 | Control mode: `capture-pane -p -J -S -` | 200 of 200 lines; the long line as one line |
| 9 | Control mode: the same without `-J` | long line split into rows |
| 10 | Control mode: live output | `%output` with the program's bytes, octal-escaped, long line unbroken |
| 11 | Control mode: OSC 52 from a program | present in `%output`; tmux also reports `%paste-buffer-changed` |
| 12 | Control mode: resize from 40 to 80 columns | history reflowed; long line became one 80-column row plus remainder |
| 13 | `capture-pane -e` keeps colour escapes | yes |
| 14 | `new-session -A -s name` attaches if the session exists and creates it if not | yes |

Limits: no real terminal emulator or touch selection was involved, only the
byte streams a terminal would receive. tmux 3.2 was not tested. Control mode
was not run over SSH.

Still to do on device (milestone M2):

1. Attach in control mode to a session with 5,000 lines of history,
   including wrapped lines, wide characters and colours.
2. Long-press in the visible area, drag upward past the top so the view
   scrolls into history, release, and copy.
3. Paste into Notes and compare with the source text.
4. Repeat with a full-screen program (vim) open, then closed.
5. Repeat in plain mode to confirm the documented limitation.

Pass: the pasted text equals the source byte for byte apart from trailing
spaces; wrapped lines have no inserted line breaks; scrolling while dragging
is smooth.

### S3. AutoFill for a host with no associated domain: partly run

Needs a physical device. The capability itself is documented (section 4.5).

First run, 1 January 2027, on an iPhone Air with TestFlight build 0.1.0 (1)
and Apple Passwords, as the project owner reported it:

- For user `gh-runner` on host `crane`, a MagicDNS short name, the sheet
  offered AutoFill, the owner chose the entry, and the field was filled in
  one step (20 characters at once) with the sheet still present. For this
  kind of entry the fill works in an app with no associated domain.
- iOS then offered to save the app for that password. The plan expected no
  prompt. The second run, below, recorded it.

Second run, the same day, with build 0.1.0 (2), for user `gh-runner` with
the host typed as `griffin` and a Passwords entry titled "Crane
(gh-runner)":

- The system's list is headed "Choose a password to use for "OwnTerm"". The
  owner found the entry by searching for "Gh".
- The prompt comes on choosing the entry, before the fill, not after the
  sheet closes. It reads: "Use the password for "Crane (gh-runner)" with
  the app "OwnTerm"? Add this app to have AutoFill suggest this password
  the next time you sign in to "OwnTerm"." The choices are Use Password
  Once (highlighted), Use & Add App, and Cancel.
- The field was then filled in one step (20 characters at once). Which
  choice was tapped is not recorded. No prompt is visible on the screen
  after the sheet closed.
- It is a prompt to link the entry to the app, not to save a password. The
  link is to OwnTerm as a whole because iOS is given no host. Section 4.5
  now has the prompt as step 6.
- Taps from the sheet to a filled field: the key or Passwords, Face ID, the
  search text, the entry, Use Password Once. One more than planned.

Third run, the same day, with build 0.1.0 (3), after the owner had tapped
Use & Add App for the `gh-runner` entry:

- The keyboard is up when the sheet appears. iOS hides it in screenshots of
  a secure field, which is why the second run's screenshot showed none.
- For a different user and host (`ownterm@example.com`) the sheet offered
  "Choose a saved password to use" with four choices: "gh-runner", marked
  "password for this app — Passwords"; 1Password; Passwords; and Cancel. So
  an added entry is offered for any user and host, as the wording said.
- The entry is shown by its user name, not by its title "Crane
  (gh-runner)".
- 1Password is installed on the device and is offered as a source. A fill
  from it has not been run.
- The owner finds this useful: the list shows the passwords added to
  OwnTerm. Section 4.5 records the decision to advise Use & Add App.
- Still to run: add a second entry and see how the two are listed, above
  all two entries with the same user name; count the taps from the list to
  a filled field; a fill from 1Password; entries for an IPv4 address and
  for a public host name; step 4 (needs the terminal view of M2).

Steps:

1. In the Passwords app create three entries whose website is a public host
   name, a MagicDNS short name, and an IPv4 address.
2. Build a minimal app with no associated domains and a sheet containing a
   read-only user label and a `SecureField` with content type `.password`.
3. Present the sheet and focus the field. Tap the key icon or "Passwords",
   authenticate, search for each entry and select it.
4. Repeat with the same field type hosted over a terminal view that is first
   responder before the sheet appears.
5. Repeat with a third-party password manager enabled as an AutoFill
   provider.

Pass: all three entries can be created and filled; the fill lands in the
field after Face ID with the sheet still present; no save prompt to Apple
Passwords appears after dismissal. Record the tap count. The prompt to add
the app, which comes before the fill, is not that save prompt.

Fail: Passwords rejects non-URL websites, or the key icon is not offered for
the field. Then the host editor's guidance changes to match what is accepted
and the app's own Keychain save becomes the primary path.

### S4. Resume on a second device through iCloud: not run

Needs an iPhone and an iPad on the same Apple Account. Nothing about it is
proven.

Steps:

1. Minimal app on both devices with the iCloud (CloudKit), Keychain and
   push entitlements.
2. On iPhone, write one synchronisable Keychain item and one CloudKit record
   with an `encryptedValues` field through `CKSyncEngine`.
3. On iPad, bring the app to the foreground and read both. Record the delay.
4. Try to create a synchronisable Keychain item with `.userPresence` access
   control; record whether it is accepted and whether it syncs.
5. Repeat step 3 with iCloud Keychain turned off on the iPad, and with the
   iPad signed out of iCloud.
6. Remove the remote-notification background mode, keep the push
   entitlement, and repeat step 3.
7. Set a current `NSUserActivity` on iPhone; check that the iPad offers it,
   and that it stops being offered when the iPhone app is backgrounded.

Pass: both items arrive within 30 seconds of foregrounding the iPad on a
good network; the off and signed-out cases fail cleanly with a detectable
state; step 6 still syncs on foreground.

Fail: Keychain items take minutes or never arrive. Then keys need another
transfer path (for example a one-time QR code between devices) and the
design in section 4.6 changes.
