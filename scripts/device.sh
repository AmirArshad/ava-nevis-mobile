#!/bin/sh
# Builds the optimised (Release) app, installs it on your iPhone or iPad and
# opens it there, with no debugger attached. Use it for speed, heat and battery.
#
#   scripts/device.sh              the device; the simulator if none is reachable
#   scripts/device.sh --replace    install even if the app is open on the device
#   scripts/device.sh --simulator  go straight to the simulator
#   scripts/device.sh --trial      the background trial instead: a build of its own that
#                                  opens a page to find out what goes on when the phone
#                                  is locked. Works with --simulator and --replace
#   scripts/device.sh --trial-results <folder>   fetches what the trial wrote
#
# Without a reachable device it opens the same Release build in the simulator and
# says so. That is good for looking at screens. It proves nothing about real
# audio, models, speed, memory, heat or battery.
#
# Only a missing device leads to the simulator. A build, signing or install error
# stops the script.
#
# AVANEVIS_DEVICE        device name or UDID, when more than one is connected
# AVANEVIS_SIMULATOR     simulator name (default: iPhone 18 Pro Max)
# AVANEVIS_DERIVED_DATA  where build products go (default: build/DerivedData)
set -eu
. "$(dirname "$0")/common.sh"

replace=0
simulator_only=0
trial=""
results=""
if [ "${1:-}" = --trial-results ]; then
    [ $# -eq 2 ] || { echo "usage: scripts/device.sh --trial-results <folder>" >&2; exit 2; }
    results="$2"
    shift 2
fi
for argument in "$@"; do
    case "$argument" in
        --trial) trial=1 ;;
        --replace) replace=1 ;;
        --simulator) simulator_only=1 ;;
        *) echo "usage: scripts/device.sh [--replace] [--simulator] [--trial]" >&2; exit 2 ;;
    esac
done

if [ -n "$trial" ]; then
    # Its own build products: every Swift file is compiled with another condition, and
    # nothing of it can end up in a build for people.
    DERIVED_DATA="$DERIVED_DATA-trial"
    # check-bundle.sh refuses the trial's code without it.
    export AVANEVIS_TRIAL=1
fi
# The two callers of xcodebuild put this last.
trial_setting='OTHER_SWIFT_FLAGS=$(inherited) -D BACKGROUND_TRIAL'

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

bundle_id() {
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Info.plist"
}

# Prints the UDID of the device to use, or nothing when none is reachable.
# Fails when several are and none was chosen, or when devices cannot be listed.
find_device() {
    xcrun devicectl list devices --timeout 15 --json-output "$work/devices.json" >"$work/list.log" 2>&1 \
        || { cat "$work/list.log" >&2; return 1; }
    python3 - "$work/devices.json" "${AVANEVIS_DEVICE:-}" <<'PY'
import json, sys

path, wanted = sys.argv[1:]
found = []
for device in json.load(open(path))["result"]["devices"]:
    hardware = device.get("hardwareProperties", {})
    connection = device.get("connectionProperties", {})
    if hardware.get("reality") == "simulated" or hardware.get("platform") != "iOS":
        continue
    if connection.get("pairingState") != "paired":
        continue
    # "disconnected" is a device in reach with no open connection yet.
    if connection.get("tunnelState") not in ("connected", "disconnected"):
        continue
    name = device.get("deviceProperties", {}).get("name", "")
    if wanted and wanted not in (name, hardware.get("udid")):
        continue
    found.append(hardware["udid"])
if len(found) > 1:
    sys.exit("device: several devices are connected; choose one with AVANEVIS_DEVICE")
print("".join(found))
PY
}

stop_if_open() {
    [ "$replace" -eq 0 ] || return 0
    xcrun devicectl device info processes --device "$1" --timeout 30 --json-output "$work/processes.json" >"$work/processes.log" 2>&1 \
        || { cat "$work/processes.log" >&2; echo "device: could not check whether AvaNevis is open on the device" >&2; exit 1; }
    if grep -qE 'AvaNevis\.app(\\?/)AvaNevis"' "$work/processes.json"; then
        echo "device: AvaNevis is open on the device. Installing closes it and would cut off a recording." >&2
        echo "device: close the app there, or run this again with --replace." >&2
        exit 1
    fi
}

run_on_device() {
    if [ ! -f "$REPO_ROOT/App/Config/Local.xcconfig" ]; then
        echo "device: App/Config/Local.xcconfig is missing. Copy Local.xcconfig.example there and set your team." >&2
        exit 1
    fi
    stop_if_open "$1"
    # As in build.sh: only the app of this build may be checked and installed.
    app="$DERIVED_DATA/Build/Products/Release-iphoneos/AvaNevis.app"
    rm -rf "$app"
    need_libraries
    echo "device: building Release for the device"
    limited xcodebuild build -quiet \
        -project "$REPO_ROOT/AvaNevis.xcodeproj" -scheme AvaNevis -configuration Release \
        -destination "id=$1" -derivedDataPath "$DERIVED_DATA" \
        -packageAuthorizationProvider netrc -skipPackageUpdates -allowProvisioningUpdates \
        COMPILER_INDEX_STORE_ENABLE=NO ${trial:+"$trial_setting"}
    "$REPO_ROOT/scripts/check-bundle.sh" "$app"
    # Again: the app may have been opened while the build ran.
    stop_if_open "$1"
    xcrun devicectl device install app --device "$1" "$app" >"$work/install.log" 2>&1 \
        || { cat "$work/install.log" >&2; echo "device: the install failed" >&2; exit 1; }
    if xcrun devicectl device process launch --device "$1" "$(bundle_id "$app")" >"$work/launch.log" 2>&1; then
        echo "device: DEVICE - the Release build is installed and open"
    else
        cat "$work/launch.log" >&2
        echo "device: DEVICE - the Release build is installed but did not open. Unlock the device and open AvaNevis there."
    fi
}

run_on_simulator() {
    app="$DERIVED_DATA/Build/Products/Release-iphonesimulator/AvaNevis.app"
    rm -rf "$app"
    echo "device: building Release for the simulator ($SIMULATOR)"
    xcode build -configuration Release -destination "platform=iOS Simulator,name=$SIMULATOR" ONLY_ACTIVE_ARCH=YES ${trial:+"$trial_setting"}
    "$REPO_ROOT/scripts/check-bundle.sh" "$app"
    xcrun simctl bootstatus "$SIMULATOR" -b >/dev/null
    xcrun simctl install "$SIMULATOR" "$app"
    xcrun simctl launch "$SIMULATOR" "$(bundle_id "$app")" >/dev/null
    # Xcode 27 shows simulators in Device Hub; earlier versions in Simulator.
    for viewer in "$DEVELOPER_DIR/../Applications/DeviceHub.app" "$DEVELOPER_DIR/Applications/Simulator.app"; do
        [ -d "$viewer" ] || continue
        open "$viewer" || echo "device: could not open the simulator window; open it from Xcode" >&2
        break
    done
    echo "device: SIMULATOR - the Release build is open in $SIMULATOR. Nothing was installed on a device."
}

if [ -n "$results" ]; then
    udid="$(find_device)"
    [ -n "$udid" ] || { echo "device: no paired iPhone or iPad is reachable" >&2; exit 1; }
    mkdir -p "$results"
    # As in Xcode: an identifier in Local.xcconfig counts instead of the shared one.
    identifier="$(cat "$REPO_ROOT/App/Config/Shared.xcconfig" "$REPO_ROOT/App/Config/Local.xcconfig" 2>/dev/null \
        | sed -n 's/^AVANEVIS_BUNDLE_ID = //p' | tail -1)"
    # Reads only, and only this folder. Works while the app is open.
    xcrun devicectl device copy from --device "$udid" --domain-type appDataContainer \
        --domain-identifier "$identifier" \
        --source "Documents/Background trial" --destination "$results"
    exit
fi

# The trial's sound: two of the Mac's voices, in a Swift file that is there only while the
# trial is built. It is not in Git and not in any other build.
if [ -n "$trial" ]; then
    sound="$REPO_ROOT/App/AvaNevis/System/Trial/TrialSoundData.swift"
    trap 'rm -rf "$work" "$sound"' EXIT
    python3 "$REPO_ROOT/scripts/trial-sound.py" "$work" "$sound"
fi

udid=""
if [ "$simulator_only" -eq 0 ]; then
    udid="$(find_device)"
    [ -n "$udid" ] || echo "device: no paired iPhone or iPad is reachable; using the simulator instead"
fi
if [ -n "$udid" ]; then run_on_device "$udid"; else run_on_simulator; fi
