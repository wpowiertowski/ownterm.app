#!/bin/sh
#
# Xcode Cloud: build the Go bridge.
#
# The app target links Bridge/build/OwnTermBridge.xcframework, which is built from source
# and never committed (docs/ARCHITECTURE.md, threat T11). Xcode Cloud's image has no Go
# toolchain, so this installs one and builds the archive before xcodebuild runs.
#
# The Go version is the `toolchain` line of Bridge/go.mod. Homebrew only provides a `go`
# command to start from: GOTOOLCHAIN makes it fetch exactly that version, which Go verifies
# against its checksum database.

set -eu

cd "${CI_PRIMARY_REPOSITORY_PATH:?CI_PRIMARY_REPOSITORY_PATH is not set}"

toolchain="$(sed -n 's/^toolchain //p' Bridge/go.mod)"
[ -n "$toolchain" ] || { echo "error: no toolchain line in Bridge/go.mod" >&2; exit 1; }

if ! command -v go >/dev/null 2>&1; then
	HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install go
fi
export GOTOOLCHAIN="$toolchain"
go version

# An archive needs only the device slice. Any other action, or an unset variable, gets the
# simulator slices too: slower, but never wrong.
case "${CI_XCODEBUILD_ACTION:-}" in
	archive) mode=ios-device ;;
	*) mode=ios ;;
esac
echo "Building the bridge ($mode) for action '${CI_XCODEBUILD_ACTION:-unset}'."
scripts/build-bridge.sh "$mode"

# SwiftTerm generates two source files with a build plugin. Xcode refuses a package plugin
# nobody has approved, and Xcode Cloud has nobody to ask. The plugin is fixed by the exact
# version in Package.resolved (docs/RELEASING.md). The key's spelling is Xcode's own.
defaults write com.apple.dt.Xcode IDESkipPackagePluginFingerprintValidatation -bool YES
