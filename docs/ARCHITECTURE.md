# OwnTerm architecture plan

Status: proposal, not yet implemented. No app code exists.
Last updated: 2027-01-01.

OwnTerm is a native SSH client for iPhone and iPad. This document records what
it is for, the technical decisions behind it, how the code will be organised,
and the order in which it will be built.

## How to read this document

Every key claim carries one of three labels:

| Label | Meaning |
|---|---|
| **verified** | Checked against a current primary source on the date above. The link follows the claim. |
| **tested** | Observed in a spike run for this plan. The spike and its limits are described in [Appendix A](#appendix-a-spikes). |
| **assumption** | Not checked, or cannot be checked without hardware this plan did not have. Treat as a risk until a spike replaces it. |

A claim with no label is a design choice, not a statement of fact.

## Contents

1. [Goals](#1-goals)
2. [Constraints](#2-constraints)
3. [Assumptions](#3-assumptions)

Later sections are added by the pull requests stacked on this one: technical
decisions and sources; module structure, protocols, state machine and data
flow; security model and testing strategy; v1 scope, milestones, risks and the
summary.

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
