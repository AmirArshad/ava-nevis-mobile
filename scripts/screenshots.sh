#!/bin/sh
# Takes pictures of the app's preview pages in the simulator. Starts the
# simulator once, takes every variant, and shuts it down again if it was off.
#
#   scripts/build.sh                               first: the app to look at
#   scripts/screenshots.sh Import <state>...       one picture per state and look
#
# The first word is the preview: Record, Import, History, Settings or Setup. The
# states are listed in the *DebugHost.swift file of that page.
#
# AVANEVIS_APPEARANCES   default: "light dark"
# AVANEVIS_TEXT_SIZES    default: "large", the standard size; for a big one add
#                        "accessibility-extra-large"
# AVANEVIS_SHOT_WAIT     seconds between the start and the picture (default: 3); the
#                        saved states of Record need about 8
# AVANEVIS_SHOTS         where the pictures go (default: build/screenshots/<preview>)
# AVANEVIS_SIMULATOR, AVANEVIS_DERIVED_DATA  as in test.sh
set -eu
. "$(dirname "$0")/common.sh"

usage() { echo "usage: scripts/screenshots.sh Record|Import|History|Settings|Setup <state>..." >&2; exit 2; }
[ $# -ge 2 ] || usage
preview="$1"
shift
case "$preview" in Record|Import|History|Settings|Setup) ;; *) usage ;; esac

app="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/AvaNevis.app"
[ -d "$app" ] || { echo "screenshots: no app at $app. Run scripts/build.sh first." >&2; exit 1; }
bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
shots="${AVANEVIS_SHOTS:-$REPO_ROOT/build/screenshots/$preview}"
mkdir -p "$shots"

# One device from here on, by its UDID: a name can belong to several.
devices="$(xcrun simctl list devices available --json)"
found="$(printf '%s' "$devices" | python3 -c '
import json, sys
wanted = sys.argv[1]
found = [d for group in json.load(sys.stdin)["devices"].values() for d in group if wanted in (d["name"], d["udid"])]
if len(found) != 1:
    sys.exit(f"screenshots: {len(found)} simulators are called {wanted}; choose one with AVANEVIS_SIMULATOR (name or UDID)")
print(found[0]["udid"], found[0]["state"])
' "$SIMULATOR")"
device="${found%% *}"
state_before="${found#* }"
appearance=""
text_size=""
put_back() {
    code=$?
    trap - EXIT
    failed=0
    [ -z "$appearance" ] || xcrun simctl ui "$device" appearance "$appearance" || failed=1
    [ -z "$text_size" ] || xcrun simctl ui "$device" content_size "$text_size" || failed=1
    [ "$state_before" != Shutdown ] || xcrun simctl shutdown "$device" || failed=1
    if [ "$failed" -ne 0 ]; then
        echo "screenshots: the simulator could not be put back as it was; check its look, text size and state" >&2
        [ "$code" -ne 0 ] || code=1
    fi
    exit "$code"
}
trap put_back EXIT
trap 'exit 130' INT TERM

limited xcrun simctl bootstatus "$device" -b >/dev/null
appearance="$(xcrun simctl ui "$device" appearance)"
text_size="$(xcrun simctl ui "$device" content_size)"
xcrun simctl install "$device" "$app"

for size in ${AVANEVIS_TEXT_SIZES:-large}; do
    xcrun simctl ui "$device" content_size "$size"
    for look in ${AVANEVIS_APPEARANCES:-light dark}; do
        xcrun simctl ui "$device" appearance "$look"
        for state in "$@"; do
            # The settings page asks for the bare argument, the others for its value.
            xcrun simctl launch --terminate-running-process "$device" "$bundle" "-${preview}Preview" "$state" >/dev/null
            sleep "${AVANEVIS_SHOT_WAIT:-3}"
            name="$state-$look"
            [ "$size" = large ] || name="$name-$size"
            xcrun simctl io "$device" screenshot "$shots/$name.png" >/dev/null
            echo "$shots/$name.png"
        done
    done
done
