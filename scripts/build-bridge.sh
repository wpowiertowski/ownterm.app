#!/usr/bin/env bash
# Builds the Go bridge as a C archive.
#
#   scripts/build-bridge.sh host   Archive for this machine. Prints the directory that holds it
#                                  as the last line of output; scripts/test.sh passes that to SwiftPM.
#   scripts/build-bridge.sh ios    OwnTermBridge.xcframework for device and simulator (needs Xcode).
#   scripts/build-bridge.sh ios-device
#                                  The same xcframework with the device slice only. Enough for an
#                                  archive, and a third of the build; Xcode Cloud uses it.
#
# The app target links the xcframework from Bridge/build/ (see project.yml), so build it
# before building the app in Xcode.
#
# Output goes to Bridge/build/, which is not committed.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/Bridge/build"
header_dir="$root/Sources/COwnTermBridge/include"
lib=libowntermbridge.a
# Lowest iOS the archive itself supports. The app's own deployment target is higher.
ios_min="${OWNTERM_BRIDGE_IOS_MIN:-17.0}"

# Tailscale features left out of every build. ts_omit_logtail removes the code that uploads
# node logs to Tailscale, which OwnTerm must not do (docs/ARCHITECTURE.md, threat T12).
tags="${OWNTERM_BRIDGE_TAGS-ts_omit_logtail}"

build() { # build <output> [go build flags...]
  local output="$1"; shift
  (cd "$root/Bridge" && CGO_ENABLED=1 go build -trimpath -buildmode=c-archive -tags "$tags" "$@" -o "$output" ./cabi)
}

# Fails if a function declared in both the hand-written header and the header cgo generated
# has different types in the two. C rejects incompatible redeclarations.
# It cannot see a function that is missing from one of them; the linker reports those.
check_header() { # check_header <generated header> [compiler flags...]
  local generated="$1"; shift
  "${CC:-cc}" "$@" -fsyntax-only -x c -I "$header_dir" -include ownterm_bridge.h "$generated" \
    || { echo "error: $header_dir/ownterm_bridge.h does not match the exports in Bridge/cabi" >&2; exit 1; }
  rm -f "$generated"
}

build_ios() { # build_ios <sdk> <goarch> <clang target> <output>
  local sdk="$1" goarch="$2" target="$3" output="$4" sdkroot
  sdkroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  # Setting CGO_CFLAGS replaces Go's default of -g -O2, so they are repeated here.
  GOOS=ios GOARCH="$goarch" \
    CC="$(xcrun --sdk "$sdk" --find clang)" \
    CGO_CFLAGS="-g -O2 -isysroot $sdkroot -target $target" \
    CGO_LDFLAGS="-isysroot $sdkroot -target $target" \
    build "$output" -ldflags=-w
  rm -f "${output%.a}.h"
}

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -c1-16; }

case "${1:-host}" in
  host)
    # Match the package's macOS floor (Package.swift), or the linker warns about every
    # object in the archive.
    if [ "$(uname)" = Darwin ]; then export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"; fi
    staging="$out/host-staging"
    rm -rf "$staging"
    mkdir -p "$staging"
    build "$staging/$lib" >&2
    check_header "$staging/${lib%.a}.h" >&2
    # The directory is named after the archive's hash: see the comment in Package.swift.
    dir="$out/host-$(sha256 "$staging/$lib")"
    find "$out" -maxdepth 1 -type d -name 'host-*' ! -name host-staging ! -path "$dir" -exec rm -rf {} +
    if [ -d "$dir" ]; then rm -rf "$staging"; else mv "$staging" "$dir"; fi
    echo "$dir"
    ;;
  ios|ios-device)
    command -v xcodebuild >/dev/null || { echo "error: the ios build needs Xcode" >&2; exit 1; }
    rm -rf "$out/ios" "$out/OwnTermBridge.xcframework"
    mkdir -p "$out/ios/device"
    build_ios iphoneos arm64 "arm64-apple-ios$ios_min" "$out/ios/device/$lib"
    libraries=(-library "$out/ios/device/$lib")
    if [ "$1" = ios ]; then
      mkdir -p "$out/ios/sim-arm64" "$out/ios/sim-x86_64" "$out/ios/sim"
      build_ios iphonesimulator arm64 "arm64-apple-ios$ios_min-simulator" "$out/ios/sim-arm64/$lib"
      build_ios iphonesimulator amd64 "x86_64-apple-ios$ios_min-simulator" "$out/ios/sim-x86_64/$lib"
      lipo -create -output "$out/ios/sim/$lib" "$out/ios/sim-arm64/$lib" "$out/ios/sim-x86_64/$lib"
      libraries+=(-library "$out/ios/sim/$lib")
    fi
    # The library only, with no headers and no module map: the Swift package's COwnTermBridge
    # target provides both, so there is one copy of the header and it cannot go stale.
    xcodebuild -create-xcframework "${libraries[@]}" -output "$out/OwnTermBridge.xcframework"
    echo "built $out/OwnTermBridge.xcframework"
    ;;
  *)
    echo "usage: $0 [host|ios|ios-device]" >&2
    exit 2
    ;;
esac
