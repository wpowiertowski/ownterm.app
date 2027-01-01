#!/bin/sh
# Host keys are generated at start, so every new container has a new identity.
# Tests that need a changed host key recreate the container.
set -eu

ssh-keygen -A >/dev/null

# Optional public keys for the test account, mounted read-only by docker-compose.yml.
if [ -f /test-keys/authorized_keys ]; then
  install -d -m 700 -o ownterm -g ownterm /home/ownterm/.ssh
  install -m 600 -o ownterm -g ownterm /test-keys/authorized_keys /home/ownterm/.ssh/authorized_keys
fi

exec /usr/sbin/sshd -D -e
