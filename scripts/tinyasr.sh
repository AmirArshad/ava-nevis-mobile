#!/bin/sh
# Builds TinyASR, which Packages/TinyASRKit needs, into Packages/TinyASRKit/Frameworks.
#
#   scripts/tinyasr.sh
#
# The build and test scripts call it. Run it once by hand before you open the
# project in Xcode for the first time. When everything is there it says nothing and
# is done at once.
#
# It takes the source at one commit from build/, or downloads it to there (1 MB, file
# by file: the project's own archive also holds every model, 1.4 GB). It builds only
# when each file has the SHA-256 in Packages/TinyASRKit/source.sha256. The library uses
# no other package, so cargo needs no network. The result is for the iPhone, the
# simulator and the Mac, each for Apple's processors only.
set -eu
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

REVISION=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
TARGETS="aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin"

root="$(cd "$(dirname "$0")/.." && pwd)"
sums="$root/Packages/TinyASRKit/source.sha256"
source="$root/build/tinyasr-$REVISION"
folder="$root/Packages/TinyASRKit/Frameworks"
# Says from what the parts beside it were made. Written last.
made="$folder/made-from.txt"

wanted="$REVISION $(shasum -a 256 <"$sums") $(shasum -a 256 <"$0")"
is_there() { [ -d "$folder/tinyasr.xcframework" ] && [ "$(cat "$made" 2>/dev/null)" = "$wanted" ]; }
if is_there; then exit 0; fi

is_right() { (cd "$1" && shasum -a 256 --check --status "$sums"); } 2>/dev/null

# rustup puts them there, and not every shell looks there.
PATH="$PATH:${CARGO_HOME:-$HOME/.cargo}/bin"
if ! command -v cargo >/dev/null || ! command -v rustc >/dev/null; then
    echo "tinyasr: cargo is missing. Install Rust from https://rustup.rs, then run: rustup target add $TARGETS" >&2
    exit 1
fi
for target in $TARGETS; do
    if [ ! -d "$(rustc --print target-libdir --target "$target")" ]; then
        echo "tinyasr: Rust cannot build for $target yet. Run: rustup target add $TARGETS" >&2
        exit 1
    fi
done

mkdir -p "$root/build" "$folder"
# One run at a time: a second one would take away what a build already uses. The system
# drops the lock when this script ends, however it ends. The file stays.
exec 9>"$root/build/tinyasr.lock"
if ! python3 -c 'import fcntl, signal; signal.alarm(1200); fcntl.flock(9, fcntl.LOCK_EX)'; then
    echo "tinyasr: another run of this script does not end" >&2
    exit 1
fi
# The run before this one may have done it.
if is_there; then exit 0; fi

# What a killed run left.
rm -rf "$folder"/.new.*
# Beside the final place, so that a move is one step.
tmp="$(mktemp -d "$folder/.new.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

if [ ! -d "$source" ]; then
    echo "tinyasr: downloading the source of TinyASR (1 MB)"
    mkdir "$tmp/source"
    while read -r _ file; do
        printf 'url = "https://raw.githubusercontent.com/dkaraush/tinyasr/%s/%s"\noutput = "%s"\n' "$REVISION" "$file" "$file"
    done <"$sums" >"$tmp/files"
    (cd "$tmp/source" && curl --fail --silent --show-error --proto '=https' --create-dirs --parallel \
        --max-time 300 --config "$tmp/files") 9>&-
    if ! is_right "$tmp/source"; then
        echo "tinyasr: the download is not the source this script knows (SHA-256). Nothing was built." >&2
        exit 1
    fi
    mv "$tmp/source" "$source"
elif ! is_right "$source"; then
    echo "tinyasr: build/$(basename "$source") is not the source this script knows (SHA-256). Nothing was built. Delete it to download it again." >&2
    exit 1
fi

echo "tinyasr: building TinyASR"
# A copy of exactly the files that were checked: cargo would also use a build script or
# settings that lie beside them.
mkdir "$tmp/build"
while read -r _ file; do
    mkdir -p "$tmp/build/$(dirname "$file")"
    cp "$source/$file" "$tmp/build/$file"
done <"$sums"
set --
for target in $TARGETS; do set -- "$@" --target "$target"; done
# The library keeps the names of its source files for its own messages: no home path in the app.
(cd "$tmp/build" && env -u CARGO_ENCODED_RUSTFLAGS -u CARGO_TARGET_DIR -u CARGO_BUILD_TARGET \
    RUSTFLAGS="--remap-path-prefix=$tmp/build=tinyasr" \
    IPHONEOS_DEPLOYMENT_TARGET=26.0 MACOSX_DEPLOYMENT_TARGET=26.0 \
    cargo build --quiet --offline --release --lib --features c-api --target-dir "$tmp/build/target" "$@") 9>&-

# In a folder with the module's name: Xcode puts the headers of all such libraries into
# one folder, and a second module.modulemap there would be an error.
mkdir -p "$tmp/headers/CTinyASR"
cp "$tmp/build/include/tinyasr.h" "$tmp/headers/CTinyASR/"
printf 'module CTinyASR {\n    header "tinyasr.h"\n    export *\n}\n' >"$tmp/headers/CTinyASR/module.modulemap"
set --
for target in $TARGETS; do
    set -- "$@" -library "$tmp/build/target/$target/release/libtinyasr.a" -headers "$tmp/headers"
done
xcodebuild -create-xcframework "$@" -output "$tmp/tinyasr.xcframework" >"$tmp/log" 2>&1 9>&- || { cat "$tmp/log" >&2; exit 1; }

rm -f "$made"
rm -rf "$folder/tinyasr.xcframework"
mv "$tmp/tinyasr.xcframework" "$folder/tinyasr.xcframework"
echo "$wanted" >"$made"
