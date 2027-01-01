#!/usr/bin/env bash
# Regenerates OwnTerm.xcodeproj from project.yml with XcodeGen.
#
# The project is committed, because Xcode Cloud builds from the committed project. Run this
# after editing project.yml or adding, moving or removing files under OwnTermApp/, and commit
# the result. CI regenerates the project and fails if the committed one differs.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

# CI compares the generated project byte for byte, so the generator version is pinned there.
pinned="$(sed -n 's/^  XCODEGEN_VERSION: "\(.*\)"$/\1/p' .github/workflows/ci.yml)"
[ -n "$pinned" ] || { echo "error: XCODEGEN_VERSION not found in .github/workflows/ci.yml" >&2; exit 1; }
command -v xcodegen >/dev/null || { echo "error: xcodegen not found; install XcodeGen $pinned" >&2; exit 1; }
actual="$(xcodegen --version | awk '{print $NF}')"
if [ "$actual" != "$pinned" ]; then
  echo "error: xcodegen $actual is on PATH, but CI pins $pinned; the output would differ" >&2
  exit 1
fi

# XcodeGen names the local package reference after the directory that holds Package.swift,
# which here is the checkout itself. A checkout under another name generates a different
# project.
if [ "$(basename "$root")" != ownterm.app ]; then
  echo "warning: this checkout is not called ownterm.app, so the generated project will not" >&2
  echo "         match the committed one. Do not commit the result from here." >&2
fi

xcodegen generate
