#!/bin/sh
# Builds the app for the iOS simulator.
#
#   scripts/build.sh
#
# AVANEVIS_DERIVED_DATA  where build products go (default: build/DerivedData)
set -eu
. "$(dirname "$0")/common.sh"

xcode build -destination "generic/platform=iOS Simulator" "$@"
