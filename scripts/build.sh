#!/bin/sh
# Builds the app for the iOS simulator.
#
#   scripts/build.sh
#   scripts/build.sh -configuration Release
#
# Further arguments go to xcodebuild. Then checks the app of the built
# configuration (Debug unless -configuration names another) with
# scripts/check-bundle.sh, and fails when that app is not there. Arguments that put
# the app elsewhere are refused: an older app would be checked in its place.
#
# AVANEVIS_DERIVED_DATA  where build products go (default: build/DerivedData)
set -eu
. "$(dirname "$0")/common.sh"

# As in xcodebuild, the last -configuration counts.
configuration=Debug
previous=""
for argument in "$@"; do
    case "$argument" in
        # The settings can carry a condition: SYMROOT[sdk=iphonesimulator*]=...
        -derivedDataPath|SYMROOT[=[]*|BUILD_DIR[=[]*|CONFIGURATION_BUILD_DIR[=[]*|BUILT_PRODUCTS_DIR[=[]*|TARGET_BUILD_DIR[=[]*)
            echo "build: $argument would put the app where this script does not look for it. To build into another folder, set AVANEVIS_DERIVED_DATA." >&2
            exit 2
            ;;
    esac
    [ "$previous" != -configuration ] || configuration="$argument"
    previous="$argument"
done

xcode build -destination "generic/platform=iOS Simulator" "$@"

# The app must not contain the parts of FluidAudio it leaves out for licence
# reasons.
app="$DERIVED_DATA/Build/Products/$configuration-iphonesimulator/AvaNevis.app"
if [ ! -d "$app" ]; then
    echo "build: no app at $app, so it was not checked for excluded parts" >&2
    exit 1
fi
"$(dirname "$0")/check-bundle.sh" "$app"
