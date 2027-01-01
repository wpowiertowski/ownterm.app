#!/bin/sh
#
# Xcode Cloud: stamp the build number.
#
# App Store Connect rejects an upload whose version and build number it has already seen.
# CURRENT_PROJECT_VERSION is a literal 1 in project.yml, so without this every archive
# would upload as build 1. CI_BUILD_NUMBER is Xcode Cloud's own counter for this app. It
# reaches the app because Info.plist's CFBundleVersion is $(CURRENT_PROJECT_VERSION).
#
# The edit stays in Xcode Cloud's throwaway checkout. MARKETING_VERSION is not touched:
# bump that by hand in project.yml. Local and GitHub builds do not run this.

set -eu

if [ -z "${CI_BUILD_NUMBER:-}" ]; then
	echo "note: CI_BUILD_NUMBER is unset, so this is not an Xcode Cloud build; leaving the version alone."
	exit 0
fi
case "$CI_BUILD_NUMBER" in
	*[!0-9]*) echo "error: CI_BUILD_NUMBER is not a number: $CI_BUILD_NUMBER" >&2; exit 1 ;;
esac

cd "${CI_PRIMARY_REPOSITORY_PATH:?CI_PRIMARY_REPOSITORY_PATH is not set}"

pbxproj="OwnTerm.xcodeproj/project.pbxproj"
[ -f "$pbxproj" ] || { echo "error: $pbxproj not found in $PWD" >&2; exit 1; }

# Every configuration, so that Debug and Release agree.
sed -i '' -E "s/CURRENT_PROJECT_VERSION = [^;]*;/CURRENT_PROJECT_VERSION = ${CI_BUILD_NUMBER};/g" "$pbxproj"

stamped="$(grep -c "CURRENT_PROJECT_VERSION = ${CI_BUILD_NUMBER};" "$pbxproj" || true)"
if [ "$stamped" -eq 0 ]; then
	echo "error: no CURRENT_PROJECT_VERSION entry was rewritten; has project.yml changed?" >&2
	exit 1
fi
echo "Stamped CURRENT_PROJECT_VERSION = ${CI_BUILD_NUMBER} ($stamped configurations)."
