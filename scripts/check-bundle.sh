#!/bin/sh
# Checks that a built app contains nothing from the two parts of FluidAudio this
# project must not ship: the text-to-speech lexicon (`LuxTtsG2pResources`) and the
# prebuilt text-normalization binary (`NemoTextProcessing`). Both are licensed
# GPL-3.0-or-later; the app is MIT. The package manifest asks for the `Diarizer`
# trait only, which leaves them out today. This check fails the build if a renamed
# trait or a changed manifest brings them back.
#
#   scripts/check-bundle.sh [path to AvaNevis.app]
#
# Without a path it checks the simulator build that scripts/build.sh makes.
set -eu
. "$(dirname "$0")/common.sh"

app="${1:-$DERIVED_DATA/Build/Products/Debug-iphonesimulator/AvaNevis.app}"
[ -d "$app" ] || { echo "check-bundle: no app at $app" >&2; exit 2; }

failed=0

# Files, folders and resource bundles named after either part.
found="$(find "$app" \( -iname '*LuxTtsG2pResources*' -o -iname '*NemoTextProcessing*' \) -print)"
if [ -n "$found" ]; then
    echo "check-bundle: excluded FluidAudio parts are in the app:" >&2
    echo "$found" >&2
    failed=1
fi

# Symbols in every binary: the C interface of the prebuilt binary (`nemo_...`),
# defined or merely referenced, and anything from either Swift or Clang module.
# Plain strings are not checked: FluidAudio's own log text names the engine.
binaries="$(find "$app" -type f \( -perm -u+x -o -name '*.dylib' \) -print)"
old_ifs="$IFS"
IFS='
'
for binary in $binaries; do
    file "$binary" | grep -q 'Mach-O' || continue
    symbols="$(xcrun nm -a "$binary" 2>/dev/null | grep -E ' _nemo_|18LuxTtsG2pResources|18NemoTextProcessing' || true)"
    if [ -n "$symbols" ]; then
        echo "check-bundle: symbols of excluded FluidAudio parts in $binary:" >&2
        echo "$symbols" | head -20 >&2
        failed=1
    fi
done
IFS="$old_ifs"

[ "$failed" -eq 0 ] || exit 1
echo "check-bundle: no excluded FluidAudio parts in $(basename "$app")"
