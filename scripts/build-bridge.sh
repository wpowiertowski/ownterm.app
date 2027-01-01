#!/usr/bin/env bash
# Builds the Go bridge as a C archive.
#
#   scripts/build-bridge.sh host   Archive for this machine, used by `swift test`.
#   scripts/build-bridge.sh ios    OwnTermBridge.xcframework for device and simulator (needs Xcode).
#
# Output goes to Bridge/build/, which is not committed.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/Bridge/build"
header_dir="$root/Sources/COwnTermBridge/include"
lib=libowntermbridge.a
# Lowest iOS the archive itself supports. The app's own deployment target is higher.
ios_min="${OWNTERM_BRIDGE_IOS_MIN:-17.0}"

build() { # build <output> [go build flags...]
  local output="$1"; shift
  (cd "$root/Bridge" && CGO_ENABLED=1 go build -trimpath -buildmode=c-archive "$@" -o "$output" ./cabi)
  rm -f "${output%.a}.h" # cgo's generated header; the hand-written one is the contract
}

build_ios() { # build_ios <sdk> <goarch> <clang target> <output>
  local sdk="$1" goarch="$2" target="$3" output="$4" sdkroot
  sdkroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  GOOS=ios GOARCH="$goarch" \
    CC="$(xcrun --sdk "$sdk" --find clang)" \
    CGO_CFLAGS="-isysroot $sdkroot -target $target" \
    CGO_LDFLAGS="-isysroot $sdkroot -target $target" \
    build "$output" -tags ios -ldflags=-w
}

case "${1:-host}" in
  host)
    mkdir -p "$out/host"
    build "$out/host/$lib"
    echo "built $out/host/$lib"
    ;;
  ios)
    command -v xcodebuild >/dev/null || { echo "error: the ios build needs Xcode" >&2; exit 1; }
    rm -rf "$out/ios" "$out/OwnTermBridge.xcframework"
    mkdir -p "$out/ios/device" "$out/ios/sim-arm64" "$out/ios/sim-x86_64" "$out/ios/sim"
    build_ios iphoneos arm64 "arm64-apple-ios$ios_min" "$out/ios/device/$lib"
    build_ios iphonesimulator arm64 "arm64-apple-ios$ios_min-simulator" "$out/ios/sim-arm64/$lib"
    build_ios iphonesimulator amd64 "x86_64-apple-ios$ios_min-simulator" "$out/ios/sim-x86_64/$lib"
    lipo -create -output "$out/ios/sim/$lib" "$out/ios/sim-arm64/$lib" "$out/ios/sim-x86_64/$lib"
    xcodebuild -create-xcframework \
      -library "$out/ios/device/$lib" -headers "$header_dir" \
      -library "$out/ios/sim/$lib" -headers "$header_dir" \
      -output "$out/OwnTermBridge.xcframework"
    echo "built $out/OwnTermBridge.xcframework"
    ;;
  *)
    echo "usage: $0 [host|ios]" >&2
    exit 2
    ;;
esac
