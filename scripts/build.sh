#!/bin/sh
# Builds the app for the iOS simulator.
#
#   scripts/build.sh
#   scripts/build.sh -configuration Release
#
# Further arguments go to xcodebuild. Then checks the app of the built
# configuration (Debug unless -configuration names another) with
# scripts/check-bundle.sh, and fails when that app is not there.
#
# AVANEVIS_DERIVED_DATA  where build products go (default: build/DerivedData)
set -eu
. "$(dirname "$0")/common.sh"

# As in xcodebuild, the last -configuration counts.
configuration=Debug
previous=""
for argument in "$@"; do
    [ "$previous" != -configuration ] || configuration="$argument"
    previous="$argument"
done

xcode build -destination "generic/platform=iOS Simulator" "$@"

# The app must not contain the parts of FluidAudio it leaves out for licence
# reasons. Arguments that put the product elsewhere make this script fail; check
# such a build by passing its path to check-bundle.sh.
app="$DERIVED_DATA/Build/Products/$configuration-iphonesimulator/AvaNevis.app"
if [ ! -d "$app" ]; then
    echo "build: no app at $app, so it was not checked for excluded parts" >&2
    exit 1
fi
"$(dirname "$0")/check-bundle.sh" "$app"
