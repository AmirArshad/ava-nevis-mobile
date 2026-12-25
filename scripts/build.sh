#!/bin/sh
# Builds the app for the iOS simulator.
#
#   scripts/build.sh
#
# Then checks the built app with scripts/check-bundle.sh.
#
# AVANEVIS_DERIVED_DATA  where build products go (default: build/DerivedData)
set -eu
. "$(dirname "$0")/common.sh"

xcode build -destination "generic/platform=iOS Simulator" "$@"

# The app must not contain the parts of FluidAudio it leaves out for licence
# reasons. A build with other settings puts its product elsewhere; check that one
# by passing its path to check-bundle.sh.
app="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/AvaNevis.app"
if [ -d "$app" ]; then
    "$(dirname "$0")/check-bundle.sh" "$app"
fi
