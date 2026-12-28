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
# Without a path it checks the Debug simulator build that scripts/build.sh makes.
#
# A binary whose local symbols were stripped is judged by its dSYM, looked for
# beside the app and, for an app inside an archive, in the archive's dSYMs
# folder. Without a dSYM of the same build the check fails: it cannot tell.
#
# Exit 0: checked and clean. 2: no app at the path. 1: anything else.
set -eu
. "$(dirname "$0")/common.sh"

app="${1:-$DERIVED_DATA/Build/Products/Debug-iphonesimulator/AvaNevis.app}"
[ -d "$app" ] || { echo "check-bundle: no app at $app" >&2; exit 2; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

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

fail() {
    echo "check-bundle: $*" >&2
    failed=1
}

# Writes the symbols of one architecture of a binary to a file.
read_symbols() { # file to write, architecture, binary, further nm options
    out="$1" arch="$2" file="$3"
    shift 3
    if ! xcrun nm -a -arch "$arch" "$@" "$file" >"$out" 2>"$work/errors"; then
        fail "could not read the symbols of $file, so it is not checked:"
        head -5 "$work/errors" >&2
        return 1
    fi
}

forbidden() { # symbol file, binary or dSYM it came from
    symbols="$(grep -E ' _nemo_|18LuxTtsG2pResources|18NemoTextProcessing' "$1" || true)"
    [ -n "$symbols" ] || return 0
    fail "symbols of excluded FluidAudio parts in $2:"
    echo "$symbols" | head -20 >&2
}

# Stripping removes the local symbols (`strip -S` keeps them, and they are what
# counts here). A local symbol has a lower-case type letter.
has_local_symbols() {
    grep -qE '^[0-9a-f]+ [a-z] ' "$1"
}

# A preview library of a Debug build has no code and no symbols. Only that one.
codeless_preview() { # binary, architecture
    [ "$(basename "$1")" = __preview.dylib ] || return 1
    sizes="$(xcrun size -m -arch "$2" "$1")" || return 1
    echo "$sizes" | grep -qE 'Section __text: 0$' && ! echo "$sizes" | grep -qE 'Section __text: [1-9]'
}

# One "UUID (architecture)" line for each architecture in a binary or dSYM.
uuids() {
    xcrun dwarfdump --uuid "$1" 2>/dev/null | sed -n 's/^UUID: \([^ ]* ([^)]*)\).*/\1/p'
}

# Prints the dSYM file that has the UUID of every architecture of a binary. A
# dSYM of another build proves nothing.
matching_dsym() {
    ours="$(uuids "$1")"
    [ -n "$ours" ] || return 0
    beside="$(dirname "$app")"
    for dwarf in "$beside"/*.dSYM/Contents/Resources/DWARF/* "$beside"/../../dSYMs/*.dSYM/Contents/Resources/DWARF/*; do
        [ -f "$dwarf" ] || continue
        theirs="$(uuids "$dwarf")"
        if [ -z "$(echo "$ours" | grep -vxF -e "$theirs")" ]; then
            echo "$dwarf"
            return 0
        fi
    done
}

check_binary() {
    if ! archs="$(xcrun lipo -archs "$1" 2>"$work/errors")"; then
        fail "could not read $1, so it is not checked:"
        head -5 "$work/errors" >&2
        return 0
    fi
    dsym="$(matching_dsym "$1")"
    for arch in $archs; do
        # Without --no-dyldinfo, nm makes up symbols for a stripped binary.
        read_symbols "$work/symbols" "$arch" "$1" --no-dyldinfo || continue
        forbidden "$work/symbols" "$1"
        stripped=0
        if ! has_local_symbols "$work/symbols" && ! codeless_preview "$1" "$arch"; then
            stripped=1
            # The names dyld still knows are worth a look too.
            read_symbols "$work/symbols" "$arch" "$1" || continue
            forbidden "$work/symbols" "$1"
        fi
        if [ -n "$dsym" ]; then
            read_symbols "$work/dsym-symbols" "$arch" "$dsym" || continue
            forbidden "$work/dsym-symbols" "$dsym"
            if [ "$stripped" -eq 1 ] && ! has_local_symbols "$work/dsym-symbols"; then
                fail "$1 is stripped of its symbols and its dSYM has none either, so it cannot be checked"
            fi
        elif [ "$stripped" -eq 1 ]; then
            fail "$1 is stripped of its symbols and no dSYM of this build is beside the app or in the archive, so it cannot be checked"
        fi
    done
}

find "$app" -type f \( -perm -u+x -o -name '*.dylib' \) -print >"$work/binaries"
checked=0
while IFS= read -r binary <&3; do
    if [ ! -r "$binary" ]; then
        fail "could not read $binary, so it is not checked"
        continue
    fi
    kind="$(file -b "$binary")"
    case "$kind" in *Mach-O*) ;; *) continue ;; esac
    checked=$((checked + 1))
    check_binary "$binary"
done 3<"$work/binaries"
[ "$checked" -gt 0 ] || fail "no program or library found in $app, so there was nothing to check"

[ "$failed" -eq 0 ] || exit 1
echo "check-bundle: no excluded FluidAudio parts in $(basename "$app")"
