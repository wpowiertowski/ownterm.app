#!/usr/bin/env bash
# Checks the test servers with the system ssh client. Run up.sh first.
# This also pins down the server behaviour the app's tmux probe relies on
# (docs/ARCHITECTURE.md, section 4.4).
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck disable=SC1091
set -a; . ./.env.test; set +a

fail() { echo "FAIL: $*" >&2; exit 1; }

run() { # run <host:port> <command>; prints stdout, returns the remote exit status
  local address="$1"; shift
  ssh -i "$OWNTERM_TEST_SSH_KEY" -p "${address##*:}" \
    -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    "$OWNTERM_TEST_SSH_USER@${address%%:*}" "$@"
}

# 1. Public key login works on both servers.
[ "$(run "$OWNTERM_TEST_SSH_TMUX" 'echo ok')" = ok ] || fail "key login, tmux server"
[ "$(run "$OWNTERM_TEST_SSH_NO_TMUX" 'echo ok')" = ok ] || fail "key login, no-tmux server"

# 2. The probe finds tmux 3.2 or later on the tmux server.
version="$(run "$OWNTERM_TEST_SSH_TMUX" 'command -v tmux >/dev/null && tmux -V')" || fail "probe on tmux server"
echo "tmux server reports: $version"
number="$(printf '%s' "$version" | sed -E 's/^tmux ([0-9]+)\.([0-9]+).*/\1 \2/')"
read -r major minor <<<"$number"
[ "$major" -gt 3 ] || { [ "$major" -eq 3 ] && [ "$minor" -ge 2 ]; } || fail "tmux older than 3.2: $version"

# 3. The probe fails cleanly where tmux is absent, and running tmux gives status 127.
if run "$OWNTERM_TEST_SSH_NO_TMUX" 'command -v tmux >/dev/null'; then fail "tmux found on no-tmux server"; fi
status=0; run "$OWNTERM_TEST_SSH_NO_TMUX" 'tmux -V' >/dev/null 2>&1 || status=$?
[ "$status" -eq 127 ] || fail "expected exit status 127 for missing tmux, got $status"

# 4. new-session -A creates a session, and a second connection finds the same one.
run "$OWNTERM_TEST_SSH_TMUX" 'tmux kill-server 2>/dev/null; tmux new-session -A -d -s smoke && tmux send-keys -t smoke "echo persisted-marker" Enter'
sleep 1
run "$OWNTERM_TEST_SSH_TMUX" 'tmux has-session -t smoke && tmux capture-pane -p -t smoke' | grep -q persisted-marker \
  || fail "session did not persist across connections"
if run "$OWNTERM_TEST_SSH_TMUX" 'tmux has-session -t no-such-session' 2>/dev/null; then fail "has-session succeeded for a missing session"; fi
run "$OWNTERM_TEST_SSH_TMUX" 'tmux kill-server'

echo "smoke test passed"
