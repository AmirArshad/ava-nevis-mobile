#!/bin/sh
# Builds the app for the iOS simulator, for this Mac's processor only. A caller's
# ARCHS= or -arch counts instead. A simulator build is never shipped: the licence
# check of what ships runs in scripts/device.sh and before an upload.
#
#   scripts/build.sh
#   scripts/build.sh -configuration Release
#
# Further arguments go to xcodebuild. Then checks the app of the built
# configuration (Debug unless -configuration names another) with
# scripts/check-bundle.sh. The app of an earlier build is removed first, so the one
# that is checked was made by this build. No app there afterwards is a failure:
# that is what becomes of arguments or an XCODE_XCCONFIG_FILE that build nothing,
# or put the app elsewhere, or give it another name or platform.
#
# AVANEVIS_DERIVED_DATA  where build products go (default: build/DerivedData)
set -eu
. "$(dirname "$0")/common.sh"

# As in xcodebuild, the last -configuration counts.
configuration=Debug
previous=""
# Without this, a generic destination compiles everything for two processors.
archs="ARCHS=$(uname -m)"
for argument in "$@"; do
    [ "$argument" != -arch ] || archs=""
    [ "$previous" != -configuration ] || configuration="$argument"
    previous="$argument"
done

app="$DERIVED_DATA/Build/Products/$configuration-iphonesimulator/AvaNevis.app"
rm -rf "$app"
xcode build -destination "generic/platform=iOS Simulator" ${archs:+"$archs"} "$@"

# The app must not contain the parts of FluidAudio it leaves out for licence
# reasons.
if [ ! -d "$app" ]; then
    echo "build: this build made no app at $app, so nothing was checked for excluded parts." >&2
    echo "build: to build into another folder set AVANEVIS_DERIVED_DATA, for another configuration use -configuration." >&2
    exit 1
fi
"$(dirname "$0")/check-bundle.sh" "$app"
