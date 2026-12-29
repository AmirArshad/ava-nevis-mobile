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
# scripts/check-bundle.sh, and fails when that app is not there. Arguments after
# which an older app could be checked in place of the one asked for are refused.
# Actions such as `clean` or `archive` are not: they run after `build`, and an app
# that is then gone fails the check.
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
    reason=""
    # The settings can carry a condition: SYMROOT[sdk=iphonesimulator*]=...
    case "$argument" in
        -derivedDataPath|SYMROOT[=[]*|BUILD_DIR[=[]*|CONFIGURATION_BUILD_DIR[=[]*|BUILT_PRODUCTS_DIR[=[]*|TARGET_BUILD_DIR[=[]*|CONFIGURATION[=[]*|EFFECTIVE_PLATFORM_NAME[=[]*|DEPLOYMENT_LOCATION[=[]*)
            reason="would put the app where this script does not look for it. To build into another folder, set AVANEVIS_DERIVED_DATA; to build another configuration, use -configuration."
            ;;
        PRODUCT_NAME[=[]*|TARGET_NAME[=[]*|FULL_PRODUCT_NAME[=[]*|WRAPPER_NAME[=[]*|WRAPPER_SUFFIX[=[]*|WRAPPER_EXTENSION[=[]*)
            reason="would give the app another name, so an older AvaNevis.app would be checked."
            ;;
        -arch)
            archs=""
            ;;
        -sdk|SDKROOT[=[]*)
            reason="can build for another platform than the simulator, so an older simulator app would be checked."
            ;;
        -xcconfig)
            reason="can change any build setting, also where the app goes and what it is called."
            ;;
        -destination|-scheme|-target|-alltargets|-project|-workspace)
            reason="is not allowed: this script chooses what is built and for which destination."
            ;;
        -n|-dry-run|-showBuildSettings|-showBuildSettingsForIndex|-showdestinations|-showsdks|-showTestPlans|-list|-version|-usage|-help|-license|-checkFirstLaunchStatus)
            reason="builds nothing, so an older app would be checked."
            ;;
    esac
    if [ -n "$reason" ]; then
        echo "build: $argument $reason" >&2
        exit 2
    fi
    [ "$previous" != -configuration ] || configuration="$argument"
    previous="$argument"
done

xcode build -destination "generic/platform=iOS Simulator" ${archs:+"$archs"} "$@"

# The app must not contain the parts of FluidAudio it leaves out for licence
# reasons.
app="$DERIVED_DATA/Build/Products/$configuration-iphonesimulator/AvaNevis.app"
if [ ! -d "$app" ]; then
    echo "build: no app at $app, so it was not checked for excluded parts" >&2
    exit 1
fi
"$(dirname "$0")/check-bundle.sh" "$app"
