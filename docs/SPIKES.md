# Running the device spikes

The architecture plan leaves several questions that only a physical device can answer
([Appendix A](ARCHITECTURE.md#appendix-a-spikes)). The app carries a screen for each spike
that is built so far. This page says how to run them and what to bring back. Pass and fail
criteria are in the appendix and are not repeated here.

Install a build first: [RELEASING.md](RELEASING.md).

| Spike | Screen | Status |
|---|---|---|
| S1. Embedded Tailscale node | S1: Tailscale node | Mostly run on an iPhone: sign-in, relaunch, the dial and a 4-minute suspend pass. A change from Wi-Fi to cellular recovers in 1.45 seconds once the app tells the node which interface is current. After 1 hour the dial succeeded in 4.9 seconds with no new sign-in, but two recoveries ran at once and one restarted the node, so the run has to be repeated with build 0.1.0 (3). |
| S3. AutoFill without an associated domain | S3: Password AutoFill | Partly run on an iPhone: a fill works for an entry found by searching. On choosing the entry iOS asks whether to use the password once or to add the app to it. An added entry is then offered on every host's sheet, which the plan now uses as the list of server passwords. How two entries with the same user name are listed is still to test. |
| S4. Resume on a second device through iCloud | none | Not built. Needs the iCloud and push capabilities. |

## S1. Tailscale node

What the screen does: starts a `tsnet` node inside the app, shows Tailscale's sign-in page
in a system sheet, lists the tailnet's devices, and connects to a host's port 22 to read
its SSH banner, either through the node or over the device's own network. Every event is
logged with the app's memory use.

Run on a device with the Tailscale app uninstalled and no VPN profile, or with its VPN
switched off, so that a successful dial proves the embedded node did the work.

1. **Sign in.** Start node, then Sign in to Tailscale. Complete the sign-in in the sheet.
   Expected: the sheet closes by itself when the node reaches `Running`, and the log says
   so. Note whether you had to close it by hand.
2. **Dial by MagicDNS name.** Tap a Linux host under Tailnet devices, then Read SSH banner.
   Expected: a line such as `SSH-2.0-OpenSSH_9.6`.
3. **Dial directly.** Turn off Through the tailnet, enter a host reachable without
   Tailscale, and read its banner. On the first connection to a host on your own network,
   iOS asks for local network access; note what happens if you refuse.
4. **Relaunch.** Close the app from the app switcher and open it again. Start node.
   Expected: `Running` with no new sign-in.
5. **Suspend.** With Dial again when the app returns switched on and a tailnet host
   entered, go to the Home Screen, lock the device, and come back after each of 10 seconds,
   5 minutes and 1 hour. Repeat after changing between Wi-Fi and cellular while away.
   The app tells the node which network interface is current, dials, and restarts the
   node only if that dial fails. Each return writes one log line starting with `RESULT`.
   A line with `abandoned` means iOS made the app active for a moment and suspended it
   again: that recovery was dropped, and it is not a result.
   Lines starting with `network` and `node told of` show what the system reported and
   what the node made of it.
6. **Memory and size.** Note App memory on the screen when idle and after a dial. The
   added download size is measured from the TestFlight build, not on the device.

Bring back: the log (Share, in the Log section), the device model and iOS version (the
first log line has them), and the answers to steps 1, 3 and 4. They go into the
architecture plan in place of the matching assumptions.

Limits of this version:

- Node state is in files under the app's Application Support directory, excluded from
  backups. The Keychain store of section 4.6 is not built yet.
- Nothing authenticates. The dial stops after the server's banner.
- The recovery procedure has run on a device for short suspends and for a change from
  Wi-Fi to cellular. The 1-hour case is still open: see the appendix.
- The Node section shows a warning, "getting OS base config is not supported". It is
  expected: the node cannot read the system's DNS settings on iOS.

## S3. Password AutoFill

What the screen does: presents the password sheet of section 4.5, a read-only user and
host line and a secure field, and records whether text arrived in one step (a fill or a
paste) or by typing. The password is never shown, logged or stored.

1. In the Passwords app, create three entries whose website is a public host name, a
   MagicDNS short name, and an IPv4 address. Note any that Passwords refuses.
2. For each, enter the same user and host on the screen and tap Show password sheet.
3. Tap the key above the keyboard, or Passwords. Authenticate, search for the entry and
   select it. Count the taps from the sheet appearing to the field being filled.
4. Tap Connect. The outcome line says whether the text was filled or typed.
5. On choosing an entry, iOS asks whether to use the password with the app "OwnTerm":
   Use Password Once, Use & Add App, or Cancel. Tap Use & Add App. From then on the sheet
   offers that entry for any user and host, under "Choose a saved password to use".
6. Add a second entry the same way, then a third whose user name equals one already
   added. Note how the list tells them apart: by user name only, or with the title or
   website as well.
7. Count the taps from the sheet appearing to the field being filled when the entry is
   picked from that list, and note whether Face ID is asked for.
8. Fill once from a third-party password manager, if one is enabled as an AutoFill
   provider. It appears in the same list.

Step 4 of the appendix, the same sheet over a terminal view that holds the keyboard
focus, has to wait for the terminal view of milestone M2.

Bring back: for each entry, whether it could be created and filled, the tap count, and
whether a save prompt appeared.
