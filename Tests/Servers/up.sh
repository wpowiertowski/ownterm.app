#!/usr/bin/env bash
# Starts the test servers and writes their addresses to Tests/Servers/.env.test.
#
#   Tests/Servers/up.sh            start (builds images if needed)
#   Tests/Servers/up.sh down       stop and remove
#
# Extra arguments for `docker compose build` can be given in OWNTERM_COMPOSE_BUILD_ARGS.
set -euo pipefail
cd "$(dirname "$0")"

if [ "${1:-up}" = "down" ]; then
  rm -f .env.test
  docker compose down --volumes --remove-orphans
  exit 0
fi

# A throwaway client key for the test account. Never reused outside these containers.
mkdir -p .keys
if [ ! -f .keys/id_ed25519 ]; then
  ssh-keygen -q -t ed25519 -N '' -C ownterm-test -f .keys/id_ed25519
fi
chmod 600 .keys/id_ed25519 # ssh refuses a private key that others can read
cp .keys/id_ed25519.pub .keys/authorized_keys

# Addresses are published only once the servers answer, so a failed start leaves no file
# and tests skip instead of failing to connect.
rm -f .env.test

# shellcheck disable=SC2086
docker compose build ${OWNTERM_COMPOSE_BUILD_ARGS:-}
docker compose up -d --force-recreate

# Wait until both servers answer with an SSH banner.
for port in 2201 2202; do
  for _ in $(seq 1 30); do
    banner="$(ssh-keyscan -T 2 -t ed25519 -p "$port" 127.0.0.1 2>/dev/null || true)"
    if [ -n "$banner" ]; then continue 2; fi
    sleep 1
  done
  echo "error: no SSH server on port $port after 30 s" >&2
  docker compose logs >&2
  exit 1
done
# One NAME=value per line, values unquoted and used verbatim, so that Swift and Go tests
# can read the file without a shell. Do not source it: the key path may contain spaces.
cat > .env.test <<VARS
OWNTERM_TEST_SSH_TMUX=127.0.0.1:2201
OWNTERM_TEST_SSH_NO_TMUX=127.0.0.1:2202
OWNTERM_TEST_SSH_USER=ownterm
OWNTERM_TEST_SSH_PASSWORD=ownterm-test
OWNTERM_TEST_SSH_KEY=$PWD/.keys/id_ed25519
VARS

echo "test servers are up; addresses are in $PWD/.env.test"
