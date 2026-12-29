#!/bin/sh
# Puts llama.cpp, which Packages/LlamaKit needs, into Packages/LlamaKit/Frameworks.
#
#   scripts/llama.sh
#
# The build and test scripts call it. Run it once by hand before you open the
# project in Xcode for the first time. When everything is there it says nothing and
# is done at once.
#
# It takes the official package from build/, or downloads it to there (80 MB), and
# unpacks it only when its size and SHA-256 are the ones below. The official parts
# for the iPhone and the Mac stay as they are. The package has none for the iOS
# simulator, so a small one is built from Packages/LlamaKit/Simulator/stub.c: it has
# every function and loads no model.
set -eu
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

VERSION=b13368
SIZE=80475881
SHA256=00ecc2c07b9f3c8fbbc428015e11757b431eec126ef8761b5f67dc18fa40fef6

root="$(cd "$(dirname "$0")/.." && pwd)"
name="llama-$VERSION-xcframework.zip"
zip="$root/build/$name"
stub="$root/Packages/LlamaKit/Simulator/stub.c"
folder="$root/Packages/LlamaKit/Frameworks"
# Says from what the parts beside it were made. Written last.
made="$folder/made-from.txt"

wanted="$SHA256 $(shasum -a 256 <"$stub") $(shasum -a 256 <"$0")"
is_there() { [ -d "$folder/llama.xcframework" ] && [ "$(cat "$made" 2>/dev/null)" = "$wanted" ]; }
if is_there; then exit 0; fi

is_right() { # file
    [ "$(stat -f %z "$1")" = "$SIZE" ] && [ "$(shasum -a 256 <"$1" | cut -d ' ' -f 1)" = "$SHA256" ]
}

mkdir -p "$root/build" "$folder"
# One run at a time: a second one would take away what a build already uses. The system
# drops the lock when this script ends, however it ends. The file stays.
exec 9>"$root/build/llama.lock"
if ! python3 -c 'import fcntl, signal; signal.alarm(1200); fcntl.flock(9, fcntl.LOCK_EX)'; then
    echo "llama: another run of this script does not end" >&2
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

if [ ! -f "$zip" ]; then
    echo "llama: downloading llama.cpp $VERSION (80 MB)"
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --max-time 900 --max-filesize "$SIZE" --output "$tmp/$name" \
        "https://github.com/ggml-org/llama.cpp/releases/download/$VERSION/$name" 9>&-
    if ! is_right "$tmp/$name"; then
        echo "llama: the download is not the package this script knows (size or SHA-256). Nothing was unpacked." >&2
        exit 1
    fi
    mv "$tmp/$name" "$zip"
elif ! is_right "$zip"; then
    echo "llama: build/$name is not the package this script knows (size or SHA-256). Nothing was unpacked. Delete it to download it again." >&2
    exit 1
fi

echo "llama: unpacking llama.cpp $VERSION"
mkdir "$tmp/zip"
unzip -q "$zip" -d "$tmp/zip"
new="$tmp/zip/build-apple/llama.xcframework"

# The simulator's part: the headers of the iPhone's, and our program.
part=ios-arm64_x86_64-simulator
mkdir "$new/$part"
cp -R "$new/ios-arm64/llama.framework" "$new/$part/"
framework="$new/$part/llama.framework"
rm "$framework/llama"
xcrun -sdk iphonesimulator clang -dynamiclib -O2 -Wall -Werror \
    -target arm64-apple-ios26.0-simulator -arch arm64 -arch x86_64 \
    -I "$framework/Headers" -install_name @rpath/llama.framework/llama \
    -o "$framework/llama" "$stub"
plutil -replace CFBundleSupportedPlatforms -json '["iPhoneSimulator"]' "$framework/Info.plist"
plutil -replace DTPlatformName -string iphonesimulator "$framework/Info.plist"
plutil -replace MinimumOSVersion -string 26.0 "$framework/Info.plist"
plutil -insert AvailableLibraries -json '{
    "BinaryPath": "llama.framework/llama",
    "LibraryIdentifier": "'"$part"'",
    "LibraryPath": "llama.framework",
    "SupportedArchitectures": ["arm64", "x86_64"],
    "SupportedPlatform": "ios",
    "SupportedPlatformVariant": "simulator"
}' -append "$new/Info.plist"

rm -f "$made"
rm -rf "$folder/llama.xcframework"
mv "$new" "$folder/llama.xcframework"
echo "$wanted" >"$made"
