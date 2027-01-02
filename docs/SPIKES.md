# Running the device spikes

The architecture plan leaves several questions that only a physical device can answer
([Appendix A](ARCHITECTURE.md#appendix-a-spikes)). The app carries a screen for each spike
that is built so far. This page says how to run them and what to bring back. Pass and fail
criteria are in the appendix and are not repeated here.

Install a build first: [RELEASING.md](RELEASING.md).

| Spike | Screen | Status |
|---|---|---|
| S1. Embedded Tailscale node | S1: Tailscale node | Run on an iPhone and closed: sign-in, relaunch, the dial and a 4-minute suspend pass. A change from Wi-Fi to cellular recovers in 1.45 seconds once the app tells the node which interface is current. After 1 hour 17 minutes with that change of network, the dial succeeded in 1.9 seconds without a node restart. One long suspend ended with the app's process gone, which the plan now handles as a return path of its own. A cold start on cellular reached `Running` in 3.2 seconds and a dial through the tailnet in 5.2 seconds. |
| S3. AutoFill without an associated domain | S3: Password AutoFill | Partly run on an iPhone: a fill works for an entry found by searching. On choosing the entry iOS asks whether to use the password once or to add the app to it. An added entry is then offered on every host's sheet, which the plan now uses as the list of server passwords. How two entries with the same user name are listed is still to test. |
| S4. Resume on a second device through iCloud | none | Not built. Needs the iCloud and push capabilities. |
| M1. SSH session (a milestone test, not a spike) | M1: SSH session | Built. Run in the simulator against a test server; not yet on a device. |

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
6. **Cold start.** iOS may end the app while it is away; an update does too. The screen
   then opens in its initial state. From build 0.1.0 (7), opening it in a new process
   says how the last one ended and, if the node was running and Dial again when the app
   returns is on, starts the node and dials. The line starts with `RESULT cold start`.
   To make it happen: with the node running, go to the Home Screen, close the app in the
   app switcher, open it and open this screen.
7. **Memory and size.** Note App memory on the screen when idle and after a dial. The
   added download size is measured from the TestFlight build, not on the device.

Bring back: the log (Share, in the Log section), the device model and iOS version (the
first log line has them), and the answers to steps 1, 3 and 4. They go into the
architecture plan in place of the matching assumptions.

Limits of this version:

- Node state is in files under the app's Application Support directory, excluded from
  backups. The Keychain store of section 4.6 is not built yet.
- Nothing authenticates. The dial stops after the server's banner.
- The recovery procedure has run on a device for short suspends, for a change from Wi-Fi
  to cellular, and after more than 1 hour, where it needed no node restart. The cold
  start has run on a device once, after the app was closed in the app switcher.
- The Node section shows a warning, "getting OS base config is not supported". It is
  expected: the node cannot read the system's DNS settings on iOS.

## M1. SSH session

What the screen does: logs in to a server through the Go bridge, over the tailnet or over
the device's own network, with a key or a password, and runs a login shell. The shell's
output is shown as plain text, since the terminal view comes with milestone M2. It also
measures how fast a command's output reaches Swift. It covers milestone M1's criterion
"connects over the tailnet by MagicDNS name and over direct TCP, authenticates with a key
and with a password, and streams a PTY", and its throughput criterion.

1. **Key.** Tap Generate a key.
2. **Through the tailnet, with a password.** Start the node on the S1 screen and come back.
   Enter the host's MagicDNS name and your user, leave both switches on, and tap Connect.
   The server does not know the key yet, so the password sheet appears; fill it from
   Passwords as in S3. This is S3's flow with a real login.
3. **Host key.** The screen asks whether to trust the server's key and shows its
   fingerprint. Compare it with the server's: `ssh-keygen -lf
   /etc/ssh/ssh_host_ed25519_key.pub`. Trust it. Nothing is remembered: it asks each time.
4. **Add the key.** In the Key section, tap Add the key to the connected server. It does
   what `ssh-copy-id` does: it adds the public key as a line to `~/.ssh/authorized_keys`
   of the account you are logged in to, makes the file if it is missing, and writes
   nothing if the key is already there. Note the `RESULT key install` line. Then
   disconnect and connect again: this time no password sheet appears.
5. **Shell.** Type `uname -a` and send it. Try Ctrl-C on `sleep 100`. The log line after
   connecting says which tmux the server has, where it is, and which sessions exist.
   On a Mac with tmux from Homebrew it should say `/opt/homebrew/bin/tmux`. The command
   field sends quotes and hyphens as typed, and Esc is there to leave a program such as
   `vi` that was started by mistake (Esc, then `:q!`).
6. **tmux control mode.** Tap Test tmux control mode. It makes a session named
   `ownterm-test-…`, types one command into it, reads the output, captures the screen and
   removes the session. Note the `RESULT control mode` line. Run it on each kind of
   server you use (Linux, macOS): this is milestone M2's protocol on your tmux versions.
7. **Throughput.** Tap Measure throughput. Note the `RESULT` line. Milestone M1 asks for
   10 MB/s or more; through the tailnet the network may be the limit, so repeat it over a
   direct connection on the same Wi-Fi if the server allows one.
8. **Directly.** Switch Through the tailnet off and connect to a host by its address on
   your network. On the first connection iOS asks for local network access.

Bring back: the log (Share), with the `RESULT` lines.

Limits of this version:

- No known-hosts store: every connection asks about the host key.
- The key is made by the bridge and kept in this device's Keychain. Keys held by the
  Secure Enclave and keys in iCloud Keychain come with milestone M4.
- Going to the background does nothing special, and the connection dies there. The
  connection state machine is milestone M3.

## M2. Terminal

What the screen does: once the M1 screen is connected, its first section, Terminal, lists
the server's tmux sessions and offers a new one or a login shell. Each opens a real
terminal over the whole screen. It covers milestone M2's criterion that vim, htop and a
shell with a long wrapped line survive detach and reattach, on a device.

1. **New session.** Connect as in M1. In Terminal, leave the name field empty and tap New
   session: the terminal opens under the suggested name. Type a few commands. Then try a
   name of your own: the field says why a name cannot be used.
2. **Detach and attach.** Run `seq 1 200`, then type a long command without running it, so
   that it wraps over two rows. Tap Detach. The session is in the list, with "not
   attached". Tap it: the same screen is back, the wrapped line is one line, and the
   numbers are above when you scroll up.
3. **Full-screen programs.** Open `vi` on a file, detach and attach: vi is as it was, and
   `:q` brings the shell's screen back. The same with `htop` or `top`.
4. **A second client.** Attach to the same session from a Mac (`tmux attach -t <name>`).
   Both follow what is typed in either. The list shows "attached elsewhere" for it.
5. **Rotation.** Turn the phone: the terminal takes the new size, and `tput cols` shows it.
6. **Key bar.** The row above the keyboard starts with Escape (⎋), Control (⌃) and Tab
   (⇥), then the arrows, paste, and `~ | / -`; swipe it sideways for the rest. Run
   `sleep 100`, tap ⌃ (it turns yellow) and type `c`: the command ends and ⌃ goes back.
   Hold an arrow at a prompt with text: it repeats. The last key hides the keyboard, and
   a tap on the terminal brings it back.
7. **Paste.** Copy two lines of text in another app and tap the paste key in the bar. iOS
   must not ask for permission. At a shell prompt both lines wait at the prompt, and
   nothing runs until you press Return. The button at the top right does the same.
8. **Copy from a program.** In a session, run
   `printf '\033]52;c;%s\a' "$(printf hello | base64)"`. The screen says Copied, and
   `hello` can be pasted in another app. tmux 3.2 and later needs no setting for it: in
   control mode the program's own bytes reach the app (seen with tmux 3.4).
9. **The session's end.** Type `exit` in the session's only shell: the screen says the
   session ended, and Close brings the list back without it.
10. **Login shell.** Tap Open a login shell. The bar at the top says it will not survive
   the connection. `exit` ends it.

Bring back: what differed from the steps, with a screenshot.

Limits of this version:

- A paste with line breaks is not confirmed first.
- Selection by touch is SwiftTerm's, untested: S2's device steps are still to come.
- Links in the terminal's text do nothing.
- Nothing reconnects: when the connection drops the terminal says so, and the tmux session
  waits on the server. Reconnecting is milestone M3.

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
