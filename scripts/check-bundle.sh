#!/bin/sh
# Checks that a built app contains nothing from the two parts of FluidAudio this
# project must not ship: the text-to-speech lexicon (`LuxTtsG2pResources`) and the
# prebuilt text-normalization binary (`NemoTextProcessing`, a static library of the
# Rust crate `text_processing_rs`). Both are licensed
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
# What a clean result proves: nothing in the app is named after either part, and no
# symbol of them is left in its programs and libraries or their dSYMs. It cannot see
# code whose local names were already removed before it was linked into the app:
# neither the program nor its dSYM has them then. The first guard is the trait in
# the package manifest; this check is the second.
#
# It also compares what Info.plist says about the entitlement for the Neural Engine after
# the app is left (`AvaNevisBackgroundInference`) with the signature. The app decides by the
# first and iOS by the second. A build without a team, as for the simulator, has no
# entitlements in its signature, and is not compared.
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
found="$(find "$app" \( -iname '*LuxTtsG2pResources*' -o -iname '*NemoTextProcessing*' -o -iname '*text_processing_rs*' \) -print)"
if [ -n "$found" ]; then
    echo "check-bundle: excluded FluidAudio parts are in the app:" >&2
    echo "$found" >&2
    failed=1
fi

# Symbols in every binary: the C interface of the prebuilt binary (`nemo_...`),
# defined or merely referenced, anything from either Swift or Clang module, and
# anything from the Rust crate (both of Rust's manglings write its length first).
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
    # The page of device.sh --trial, which must never reach people.
    if [ "${AVANEVIS_TRIAL:-}" != 1 ] && grep -qE '15BackgroundTrial' "$1"; then
        fail "$2 has the code of the background trial"
    fi
    # grep gives 1 when there is none, and more than that when it could not look.
    status=0
    symbols="$(grep -E ' _nemo_|18LuxTtsG2pResources|18NemoTextProcessing|18text_processing_rs' "$1")" || status=$?
    case "$status" in
        0)
            fail "symbols of excluded FluidAudio parts in $2:"
            echo "$symbols" | head -20 >&2
            ;;
        1) ;;
        *) fail "could not search the symbols of $2, so it is not checked" ;;
    esac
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
    [ "$(echo "$sizes" | sed -n 's/.*Section __text: //p')" = 0 ]
}

# Writes "UUID: <UUID> (<architecture>) <path>" lines for a binary or dSYM to a file.
read_uuids() { # file to write, binary or dSYM
    xcrun dwarfdump --uuid "$2" >"$1" 2>"$work/errors"
}

uuid_of() { # file of read_uuids, architecture
    awk -v arch="($2)" '$1 == "UUID:" && $3 == arch { print $2 }' "$1"
}

# Whether the two files of read_uuids agree on every architecture.
same_build() { # of the binary, of the dSYM, architectures
    for arch in $3; do
        ours="$(uuid_of "$1" "$arch")"
        [ -n "$ours" ] && [ "$ours" = "$(uuid_of "$2" "$arch")" ] || return 1
    done
}

# Sets $dsym to the dSYM file that has the UUID of every architecture of a binary,
# or to nothing. A dSYM of another build proves nothing, nor does one that cannot
# be read.
find_dsym() { # binary, architectures
    dsym=""
    if ! read_uuids "$work/uuids" "$1"; then
        fail "could not read which build $1 is of, so it is not checked:"
        head -5 "$work/errors" >&2
        return 1
    fi
    beside="$(dirname "$app")"
    for dwarf in "$beside"/*.dSYM/Contents/Resources/DWARF/* "$beside"/../../dSYMs/*.dSYM/Contents/Resources/DWARF/*; do
        [ -f "$dwarf" ] || continue
        read_uuids "$work/dsym-uuids" "$dwarf" || continue
        if same_build "$work/uuids" "$work/dsym-uuids" "$2"; then
            dsym="$dwarf"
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
    if [ -z "$archs" ]; then
        fail "could not tell the architectures of $1, so it is not checked"
        return 0
    fi
    find_dsym "$1" "$archs" || return 0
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

# By content: a library without the right to run or an ending is loaded all the same.
find "$app" -type f -print >"$work/files"
checked=0
while IFS= read -r binary <&3; do
    if [ ! -r "$binary" ]; then
        fail "could not read $binary, so it is not checked"
        continue
    fi
    kind="$(file -b "$binary")"
    case "$kind" in
        *"current ar archive"*|*Mach-O*\ object*|*"LLVM bitcode"*)
            fail "$binary is a static library or an object file, which has no place in an app"
            continue
            ;;
        *Mach-O*) ;;
        *) continue ;;
    esac
    checked=$((checked + 1))
    check_binary "$binary"
done 3<"$work/files"
[ "$checked" -gt 0 ] || fail "no program or library found in $app, so there was nothing to check"

inference=com.apple.developer.background-tasks.continued-processing.inference
if codesign -d -v "$app" 2>"$work/signature" >&2 && grep -q '^TeamIdentifier=' "$work/signature" &&
    ! grep -q '^TeamIdentifier=not set' "$work/signature"; then
    said="$(plutil -extract AvaNevisBackgroundInference raw -o - "$app/Info.plist" 2>/dev/null)" || said=false
    if ! codesign -d --entitlements - --xml "$app" >"$work/entitlements" 2>"$work/errors"; then
        fail "could not read the entitlements of $app, so they are not checked:"
        head -5 "$work/errors" >&2
    else
        # Empty when there are none.
        signed="$(/usr/libexec/PlistBuddy -c "Print :$inference" "$work/entitlements" 2>/dev/null)" || signed=false
        [ "$said" = "$signed" ] ||
            fail "Info.plist says AvaNevisBackgroundInference is $said, and in the signature the entitlement is $signed"
    fi
fi

[ "$failed" -eq 0 ] || exit 1
echo "check-bundle: no excluded FluidAudio parts in $(basename "$app")"
