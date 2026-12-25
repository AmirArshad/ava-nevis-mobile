#!/bin/sh
# Runs the tests.
#
#   scripts/test.sh            everything: package tests on this Mac, then the
#                              app and package tests in the iOS simulator
#   scripts/test.sh host       package tests on this Mac only (fast, no simulator)
#   scripts/test.sh host AVCaptureTests
#                              one test target or suite (a `swift test --filter`)
#   scripts/test.sh sim        simulator only
#
# AVANEVIS_SIMULATOR     simulator name (default: iPhone 18 Pro Max)
# AVANEVIS_DERIVED_DATA  where build products go (default: build/DerivedData)
#
# Neither run proves anything about real audio, models, memory or background
# behaviour. Those need a device.
set -eu
. "$(dirname "$0")/common.sh"

mode="${1:-all}"
[ $# -gt 0 ] && shift

run_host() {
    if [ $# -gt 0 ]; then
        swift test --package-path "$PACKAGE_DIR" --disable-keychain --filter "$1"
    else
        swift test --package-path "$PACKAGE_DIR" --disable-keychain
    fi
}

run_sim() {
    # The app's own tests.
    xcode test -destination "platform=iOS Simulator,name=$SIMULATOR" "$@"
    # The package's tests, on iOS this time.
    (cd "$PACKAGE_DIR" && xcodebuild test -quiet \
        -scheme AvaNevisKit-Package \
        -destination "platform=iOS Simulator,name=$SIMULATOR" \
        -derivedDataPath "$DERIVED_DATA-package" \
        -packageAuthorizationProvider netrc \
        -skipPackageUpdates \
        CODE_SIGNING_ALLOWED=NO "$@")
}

case "$mode" in
    host) run_host "$@" ;;
    sim) run_sim "$@" ;;
    all) run_host; run_sim ;;
    *) echo "usage: scripts/test.sh [all|host|sim] [filter]" >&2; exit 2 ;;
esac
