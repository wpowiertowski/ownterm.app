#!/usr/bin/env bash
# Runs the Swift tests with the Go bridge linked in. This is the full test entry point.
#
#   scripts/test.sh [swift test arguments...]
#
# Plain `swift test` also works and needs no Go toolchain, but leaves out BridgeKit.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"

OWNTERM_BRIDGE_LIB_DIR="$("$root/scripts/build-bridge.sh" host | tail -n 1)"
export OWNTERM_BRIDGE_LIB_DIR
cd "$root"
exec swift test "$@"
