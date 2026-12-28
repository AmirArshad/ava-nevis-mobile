#!/bin/sh
# Takes pictures of the app's preview pages in the simulator. Starts the
# simulator once, takes every variant, and shuts it down again if it was off.
#
#   scripts/build.sh                               first: the app to look at
#   scripts/screenshots.sh Import <state>...       one picture per state and look
#
# The first word is the preview: Record, Import, History or Settings. The states
# are listed in the *DebugHost.swift file of that page.
#
# AVANEVIS_APPEARANCES   default: "light dark"
# AVANEVIS_TEXT_SIZES    default: "large", the standard size; for a big one add
#                        "accessibility-extra-large"
# AVANEVIS_SHOTS         where the pictures go (default: build/screenshots/<preview>)
# AVANEVIS_SIMULATOR, AVANEVIS_DERIVED_DATA  as in test.sh
set -eu
. "$(dirname "$0")/common.sh"

usage() { echo "usage: scripts/screenshots.sh Record|Import|History|Settings <state>..." >&2; exit 2; }
[ $# -ge 2 ] || usage
preview="$1"
shift
case "$preview" in Record|Import|History|Settings) ;; *) usage ;; esac

app="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/AvaNevis.app"
[ -d "$app" ] || { echo "screenshots: no app at $app. Run scripts/build.sh first." >&2; exit 1; }
bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
shots="${AVANEVIS_SHOTS:-$REPO_ROOT/build/screenshots/$preview}"
mkdir -p "$shots"

was_on=0
xcrun simctl list devices booted | grep -qF "    $SIMULATOR (" && was_on=1
appearance=""
text_size=""
put_back() {
    [ -z "$appearance" ] || xcrun simctl ui "$SIMULATOR" appearance "$appearance" || true
    [ -z "$text_size" ] || xcrun simctl ui "$SIMULATOR" content_size "$text_size" || true
    [ "$was_on" -eq 1 ] || xcrun simctl shutdown "$SIMULATOR" 2>/dev/null || true
}
trap put_back EXIT
trap 'exit 130' INT TERM

limited xcrun simctl bootstatus "$SIMULATOR" -b >/dev/null
appearance="$(xcrun simctl ui "$SIMULATOR" appearance)"
text_size="$(xcrun simctl ui "$SIMULATOR" content_size)"
xcrun simctl install "$SIMULATOR" "$app"

for size in ${AVANEVIS_TEXT_SIZES:-large}; do
    xcrun simctl ui "$SIMULATOR" content_size "$size"
    for look in ${AVANEVIS_APPEARANCES:-light dark}; do
        xcrun simctl ui "$SIMULATOR" appearance "$look"
        for state in "$@"; do
            # The settings page asks for the bare argument, the others for its value.
            xcrun simctl launch --terminate-running-process "$SIMULATOR" "$bundle" "-${preview}Preview" "$state" >/dev/null
            sleep 3
            name="$state-$look"
            [ "$size" = large ] || name="$name-$size"
            xcrun simctl io "$SIMULATOR" screenshot "$shots/$name.png" >/dev/null 2>&1
            echo "$shots/$name.png"
        done
    done
done
