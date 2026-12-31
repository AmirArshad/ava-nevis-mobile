#!/bin/sh
# Tests check-bundle.sh, build.sh, test.sh, llama.sh and tinyasr.sh, with small apps made in
# a temporary folder and stand-ins for the tools. It takes seconds and builds nothing of ours.
#
#   scripts/test-scripts.sh           every case
#   scripts/test-scripts.sh changed   one part: bundle, disk, changed, llama or tinyasr
#
# The parts mostly wait, and need nothing of each other, so they run at the same time.
#
# Exit 0: every case passed.
set -eu
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
scripts="$(cd "$(dirname "$0")" && pwd)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

part="${1:-}"
case "$part" in
    "")
        for part in bundle disk changed llama tinyasr; do
            "$0" "$part" >"$tmp/$part" 2>&1 &
            eval "pid_$part=$!"
        done
        failed=0
        for part in bundle disk changed llama tinyasr; do
            eval "wait \$pid_$part" || failed=1
            cat "$tmp/$part"
        done
        cat "$tmp/bundle" "$tmp/disk" "$tmp/changed" "$tmp/llama" "$tmp/tinyasr" |
            awk '/^test-scripts: [0-9]+ of [0-9]+ cases passed/ { p += $2; c += $4 } END { print "test-scripts: " p + 0 " of " c + 0 " cases passed in all" }'
        exit "$failed"
        ;;
    bundle|disk|changed|llama|tinyasr) ;;
    *) echo "usage: scripts/test-scripts.sh [bundle|disk|changed|llama|tinyasr]" >&2; exit 2 ;;
esac

# A git hook sets GIT_DIR, GIT_INDEX_FILE and more, and the git calls below would
# write into the caller's repository. One is set to a file of ours first, so that a
# case at the end can tell whether they were really dropped.
export GIT_INDEX_FILE="$tmp/index of the caller"
unset $(git rev-parse --local-env-vars)

src="$tmp/src"
mkdir "$src"

failures=0
cases=0

# Runs a command and compares its exit code and one line of its output.
expect() { # case name, exit code, text in the output, command
    name="$1" code="$2" text="$3"
    shift 3
    cases=$((cases + 1))
    status=0
    "$@" >"$tmp/output" 2>&1 || status=$?
    if [ "$status" -eq "$code" ] && grep -qF -e "$text" "$tmp/output"; then return 0; fi
    echo "test-scripts: FAILED: $name (exit $status, expected $code with \"$text\")" >&2
    sed 's/^/    /' "$tmp/output" >&2
    failures=$((failures + 1))
}

if [ "$part" = bundle ]; then

# A program built from a line of C. -g is not needed: the symbol table counts.
program() { # name, C source, further clang options
    name="$1"
    echo "$2" >"$src/$name.c"
    shift 2
    xcrun clang "$@" -o "$src/$name" "$src/$name.c"
}

program clean 'static int helper(int x) { return x + 1; } int main(int c, char **v) { return helper(c); }'
program other 'static int another(int x) { return x * 3; } int main(int c, char **v) { return another(c) + another(2); }'
program defined 'static int helper(void) { return 0; } int nemo_normalize(void) { return 1; } int main(void) { return helper() + nemo_normalize(); }'
program referenced 'extern int nemo_normalize(void); static int helper(void) { return nemo_normalize(); } int main(void) { return helper(); }' \
    -Wl,-undefined,dynamic_lookup
# Only a local symbol: stripping leaves no trace of it in the program.
program hidden 'static int nemo_hidden(int x) { return x + 1; } int main(int c, char **v) { return nemo_hidden(c); }'
program nemo_swift 'static int helper(void) __asm__("_$s18NemoTextProcessing3fooyyF"); static int helper(void) { return 0; } int main(void) { return helper(); }'
program lux_swift 'static int helper(void) __asm__("_$s18LuxTtsG2pResources3fooyyF"); static int helper(void) { return 0; } int main(void) { return helper(); }'
# The crate of the prebuilt binary, in both manglings of Rust, and a name of
# FluidAudio's own that is close to it.
program rust_legacy 'static int helper(void) __asm__("__ZN18text_processing_rs9normalize17h0123456789abcdefE"); static int helper(void) { return 0; } int main(void) { return helper(); }'
program rust_v0 'static int helper(void) __asm__("__RNvCs64OsW42UVdB_18text_processing_rs9normalize"); static int helper(void) { return 0; } int main(void) { return helper(); }'
program own_swift 'static int helper(void) __asm__("_$s10FluidAudio18NemoTextNormalizerV9normalizeyS2SF"); static int helper(void) { return 0; } int main(void) { return helper(); }'
# What `device.sh --trial` adds, and no other build may have.
program trial 'static int helper(void) __asm__("_$s8AvaNevis15BackgroundTrialC5startyyF"); static int helper(void) { return 0; } int main(void) { return helper(); }'
program both "$(cat "$src/clean.c")" -arch arm64 -arch x86_64
: >"$src/empty.c"
xcrun clang -dynamiclib -o "$src/codeless.dylib" "$src/empty.c"
echo 'int shown(int x) { return x; }' >"$src/code.c"
xcrun clang -dynamiclib -o "$src/code.dylib" "$src/code.c"

# Makes an app for one case, in a folder with a space in its name, and names it
# in $app. Without a program the app has no binary.
new_app() { # case name, program
    app="$tmp/$1/with space/AvaNevis.app"
    mkdir -p "$app"
    echo text >"$app/Info.plist"
    [ $# -lt 2 ] || cp "$src/$2" "$app/AvaNevis"
}

dsym_of() { # program, folder for the dSYM
    mkdir -p "$2"
    xcrun dsymutil "$1" -o "$2/AvaNevis.app.dSYM" 2>/dev/null
}

strip_all() {
    xcrun strip "$@" 2>/dev/null
}

check() { # case name, exit code, text
    expect "$1" "$2" "$3" "$scripts/check-bundle.sh" "$app"
}

ok="no excluded FluidAudio parts"
symbols="symbols of excluded FluidAudio parts"
parts="excluded FluidAudio parts are in the app"

new_app clean clean
check "a clean app passes" 0 "$ok"

new_app lux clean
mkdir "$app/LuxTtsG2pResources.bundle"
check "the lexicon bundle fails" 1 "$parts"

new_app nemo clean
mkdir -p "$app/Frameworks/NemoTextProcessing.framework"
check "the normalization framework fails" 1 "$parts"

new_app rust-library clean
echo text >"$app/libtext_processing_rs.dylib"
check "a file named after the crate fails" 1 "$parts"

new_app own-name own_swift
check "FluidAudio's own normalizer name passes" 0 "$ok"

for kind in defined referenced hidden nemo_swift lux_swift rust_legacy rust_v0; do
    new_app "$kind" "$kind"
    check "a $kind symbol fails" 1 "$symbols"
done

new_app trial trial
check "the background trial fails" 1 "the code of the background trial"
expect "the background trial passes in its own build" 0 "$ok" env AVANEVIS_TRIAL=1 "$scripts/check-bundle.sh" "$app"

new_app stripped-dsym hidden
dsym_of "$app/AvaNevis" "$app/.."
strip_all "$app/AvaNevis"
check "a stripped program is judged by its dSYM" 1 "$symbols"

new_app stripped-referenced referenced
dsym_of "$app/AvaNevis" "$app/.."
strip_all "$app/AvaNevis"
check "a stripped program that references a symbol fails" 1 "$symbols"

new_app symbols-and-dsym clean
cp "$src/hidden" "$tmp/with-symbol"
dsym_of "$tmp/with-symbol" "$app/.."
cp "$tmp/with-symbol" "$app/AvaNevis"
xcrun strip -S "$app/AvaNevis" 2>/dev/null
check "a program that kept its symbols fails on them" 1 "$symbols"

new_app stripped-alone clean
strip_all "$app/AvaNevis"
check "a stripped program without a dSYM fails" 1 "no dSYM of this build"

new_app stripped-x clean
strip_all -x "$app/AvaNevis"
check "a program stripped of locals only fails without a dSYM" 1 "no dSYM of this build"

new_app stale clean
dsym_of "$src/other" "$app/.."
strip_all "$app/AvaNevis"
check "a dSYM of another build proves nothing" 1 "no dSYM of this build"

new_app stripped-clean clean
dsym_of "$app/AvaNevis" "$app/.."
strip_all "$app/AvaNevis"
check "a clean stripped program with its dSYM passes" 0 "$ok"

new_app empty-dsym clean
strip_all "$app/AvaNevis"
dsym_of "$app/AvaNevis" "$app/.."
check "a dSYM without local symbols proves nothing" 1 "its dSYM has none either"

app="$tmp/archive/with space/x.xcarchive/Products/Applications/AvaNevis.app"
mkdir -p "$app"
cp "$src/clean" "$app/AvaNevis"
dsym_of "$app/AvaNevis" "$app/../../../dSYMs"
strip_all "$app/AvaNevis"
check "the dSYM of an archive is found" 0 "$ok"

new_app universal both
dsym_of "$app/AvaNevis" "$app/.."
strip_all "$app/AvaNevis"
check "a universal program with its dSYM passes" 0 "$ok"

new_app half-dsym both
xcrun lipo "$src/both" -thin arm64 -output "$tmp/thin"
dsym_of "$tmp/thin" "$app/.."
strip_all "$app/AvaNevis"
check "a dSYM must cover every architecture" 1 "no dSYM of this build"

new_app preview clean
cp "$src/codeless.dylib" "$app/__preview.dylib"
check "a preview library without code passes" 0 "$ok"

new_app preview-code clean
cp "$src/code.dylib" "$app/__preview.dylib"
strip_all -x "$app/__preview.dylib"
check "a preview library with code is not excused" 1 "no dSYM of this build"

new_app codeless clean
cp "$src/codeless.dylib" "$app/Other.dylib"
check "only a preview library may be without symbols" 1 "no dSYM of this build"

new_app no-binary
check "an app without a binary fails" 1 "nothing to check"

new_app broken clean
head -c 600 "$src/clean" >"$app/Broken.dylib"
check "a binary that cannot be read fails" 1 "so it is not checked"

# Whatever its rights and its name are.
new_app framework clean
mkdir -p "$app/Frameworks/Good Parts.framework"
xcrun clang -dynamiclib -o "$app/Frameworks/Good Parts.framework/Good" "$src/hidden.c"
chmod 644 "$app/Frameworks/Good Parts.framework/Good"
check "a library without the right to run is looked at" 1 "$symbols"

xcrun clang -c -o "$src/hidden.o" "$src/hidden.c"
xcrun ar -rc "$src/hidden.a" "$src/hidden.o" 2>/dev/null
xcrun clang -c -arch arm64 -arch x86_64 -o "$src/both.o" "$src/clean.c"
xcrun libtool -static -o "$src/both.a" "$src/both.o"
for name in hidden.o hidden.a both.o both.a; do
    new_app "place-$name" clean
    cp "$src/$name" "$app/part"
    chmod 644 "$app/part"
    check "$name has no place in an app" 1 "no place in an app"
done

# Tools that fail. The stand-ins come first in PATH and pass on all other calls.
stand_in() { # case name, tool, lines of shell
    mkdir -p "$tmp/$1/bin"
    printf '#!/bin/sh\n%s\nexec /usr/bin/%s "$@"\n' "$3" "$2" >"$tmp/$1/bin/$2"
    chmod +x "$tmp/$1/bin/$2"
}

check_with_tools() { # case name, exit code, text, folder of the stand-ins
    expect "$1" "$2" "$3" env PATH="$tmp/$4/bin:$PATH" "$scripts/check-bundle.sh" "$app"
}

# Info.plist and the signature about the Neural Engine after the app is left. The stand-in signs for
# a team, which this Mac may not have.
stand_in inference codesign '
case "$*" in
    *--entitlements*) [ "${SIGNED:-}" != broken ] || exit 1
        [ -z "${SIGNED:-}" ] || echo "<plist version=\"1.0\"><dict><key>com.apple.developer.background-tasks.continued-processing.inference</key><$SIGNED/></dict></plist>"
        exit 0 ;;
    *) echo "TeamIdentifier=${TEAM:-ABCDE12345}" >&2; exit 0 ;;
esac'
inference() { # case name, exit code, text, what Info.plist says or nothing, what the signature says or nothing
    new_app "inference-$cases" clean
    said=""
    [ -z "$4" ] || said="<key>AvaNevisBackgroundInference</key><$4/>"
    echo "<plist version=\"1.0\"><dict>$said</dict></plist>" >"$app/Info.plist"
    export SIGNED="$5"
    check_with_tools "$1" "$2" "$3" inference
    unset SIGNED
}
differs="Info.plist says AvaNevisBackgroundInference is"
inference "both have the entitlement" 0 "$ok" true true
inference "neither has the entitlement" 0 "$ok" false ""
inference "nothing said is no entitlement" 0 "$ok" "" ""
inference "Info.plist promises what is not signed" 1 "$differs true" true ""
inference "Info.plist is silent about what is signed" 1 "$differs false" "" true
inference "entitlements that cannot be read are no proof" 1 "could not read the entitlements" true broken
export TEAM="not set"
inference "a build without a team is not compared" 0 "$ok" true ""
unset TEAM

# The dSYM is of this build for one architecture and of another for the other.
new_app part-uuid both
xcrun lipo "$src/both" -thin arm64 -output "$tmp/ours"
xcrun clang -arch x86_64 -o "$tmp/theirs" "$src/other.c"
xcrun lipo -create "$tmp/ours" "$tmp/theirs" -output "$tmp/mixed"
dsym_of "$tmp/mixed" "$app/.."
strip_all "$app/AvaNevis"
check "a dSYM of another build for one architecture proves nothing" 1 "no dSYM of this build"
stand_in part-uuid xcrun '
if [ "$1" = dwarfdump ]; then
    case "$3" in *.app/*) /usr/bin/xcrun "$@" | grep arm64; exit "${UUID_STATUS:-1}" ;; esac
fi'
check_with_tools "a failing look at the build of a program fails" 1 "could not read which build" part-uuid
export UUID_STATUS=0
check_with_tools "every architecture needs its UUID" 1 "no dSYM of this build" part-uuid
unset UUID_STATUS

new_app no-archs clean
stand_in no-archs xcrun '[ "$1" != lipo ] || exit 0'
check_with_tools "a program without an architecture fails" 1 "could not tell the architectures" no-archs

new_app no-symbols clean
stand_in no-symbols xcrun '[ "$1" != nm ] || exit 1'
check_with_tools "a failing look at the symbols fails" 1 "could not read the symbols" no-symbols

new_app failing-search defined
stand_in failing-search grep 'case "$*" in *_nemo_*) exit 2 ;; esac'
check_with_tools "a search that fails is not a clean one" 1 "could not search the symbols" failing-search

app="$tmp/missing/AvaNevis.app"
check "a missing app gives 2" 2 "no app at"

# build.sh, with an xcodebuild that puts the app prepared for a case and a
# configuration where xcodebuild would, or nothing when there is none.
# It runs in a small repository without llama.sh and tinyasr.sh. In a new checkout they
# would build the real libraries here, with this xcodebuild.
own="$tmp/own"
mkdir -p "$own/scripts"
for file in build.sh common.sh check-bundle.sh with-limit.py; do cp "$scripts/$file" "$own/scripts/"; done
mkdir "$tmp/bin"
cat >"$tmp/bin/xcodebuild" <<'EOF'
#!/bin/sh
configuration=Debug previous=""
for argument in "$@"; do
    [ "$previous" != -configuration ] || configuration="$argument"
    [ "$previous" != -derivedDataPath ] || derived="$argument"
    previous="$argument"
done
[ -d "$BUILDS/$configuration" ] || exit 0
mkdir -p "$derived/Build/Products/$configuration-iphonesimulator"
cp -R "$BUILDS/$configuration/AvaNevis.app" "$derived/Build/Products/$configuration-iphonesimulator/"
EOF
chmod +x "$tmp/bin/xcodebuild"

app_in() { # folder, "clean" or "dirty"
    mkdir -p "$1/AvaNevis.app"
    cp "$src/clean" "$1/AvaNevis.app/AvaNevis"
    [ "$2" = clean ] || mkdir "$1/AvaNevis.app/LuxTtsG2pResources.bundle"
}

builds() { # case name, configuration, "clean" or "dirty": what xcodebuild makes
    app_in "$tmp/$1/builds/$2" "$3"
}

older() { # case name, "clean" or "dirty": the app of an earlier build
    app_in "$tmp/$1/derived data/Build/Products/Debug-iphonesimulator" "$2"
}

build() { # case name, exit code, text, arguments of build.sh
    name="$1" code="$2" text="$3"
    shift 3
    expect "build.sh: $name $*" "$code" "$text" env PATH="$tmp/bin:$PATH" BUILDS="$tmp/$name/builds" \
        AVANEVIS_DERIVED_DATA="$tmp/$name/derived data" "$own/scripts/build.sh" "$@"
}

builds default Debug clean
build default 0 "$ok"

builds release Debug dirty
builds release Release clean
build release 0 "$ok" -configuration Release

builds release-dirty Debug clean
builds release-dirty Release dirty
build release-dirty 1 "$parts" -configuration Release

builds last Release dirty
builds last Debug clean
build last 0 "$ok" -configuration Release -configuration Debug

builds no-release Debug clean
build no-release 1 "made no app at" -configuration Release

build nothing-built 1 "made no app at"

# Whatever the reason is that this build makes no app there, an older one does not count.
for argument in -resolvePackageDependencies -dry-run SYMROOT=/x PRODUCT_NAME=x SDKROOT=iphoneos; do
    older older clean
    build older 1 "made no app at" "$argument"
done
older older clean
export XCODE_XCCONFIG_FILE=/x
build older 1 "made no app at"
unset XCODE_XCCONFIG_FILE

builds newer Debug clean
older newer dirty
build newer 0 "$ok"

# build.sh asks for this Mac's processor, and a caller's choice counts.
mkdir -p "$tmp/archs/bin"
printf '#!/bin/sh\necho "$*" >"%s"\nexec "%s" "$@"\n' "$tmp/archs/arguments" "$tmp/bin/xcodebuild" >"$tmp/archs/bin/xcodebuild"
chmod +x "$tmp/archs/bin/xcodebuild"
builds archs Debug clean
asked() { # case name, text in xcodebuild's arguments, arguments of build.sh
    name="$1" text="$2"
    shift 2
    expect "build.sh: $name" 0 "$text" sh -c 'arguments="$1"; shift; "$@" >/dev/null && cat "$arguments"' sh "$tmp/archs/arguments" \
        env PATH="$tmp/archs/bin:$PATH" BUILDS="$tmp/archs/builds" AVANEVIS_DERIVED_DATA="$tmp/archs/derived data" "$own/scripts/build.sh" "$@"
}
asked "one processor" "ARCHS=$(uname -m) -quiet"
asked "a caller's ARCHS comes later and counts" "ARCHS=$(uname -m) ARCHS=x86_64" ARCHS=x86_64
asked "with -arch no other one is named" "iOS Simulator -arch x86_64" -arch x86_64

fi

if [ "$part" = disk ]; then

# test.sh, with tests of the scripts that hang.
mkdir -p "$tmp/hanging/scripts" "$tmp/hanging/bin"
cp "$scripts/test.sh" "$scripts/common.sh" "$scripts/with-limit.py" "$scripts/with-test-disk.py" "$tmp/hanging/scripts"
printf '#!/bin/sh\nsleep 20\n' >"$tmp/hanging/scripts/test-scripts.sh"
printf '#!/bin/sh\nexit 0\n' >"$tmp/hanging/bin/swift"
chmod +x "$tmp/hanging/scripts/test-scripts.sh" "$tmp/hanging/bin/swift"
expect "test.sh stops tests of the scripts that hang" 124 "" env PATH="$tmp/hanging/bin:$PATH" \
    AVANEVIS_TIME_LIMIT=1 "$tmp/hanging/scripts/test.sh" host

# macOS can fail to start a program at all.
printf '#!/bin/sh\necho "posix_spawn: Undefined error: 0" >&2\nexit 1\n' >"$tmp/hanging/bin/python3"
chmod +x "$tmp/hanging/bin/python3"
for mode in all host "host AVCoreTests" sim changed; do
    # Unquoted: a mode can have a filter.
    expect "test.sh $mode fails when python3 does not start" 1 "posix_spawn" \
        env PATH="$tmp/hanging/bin:$PATH" "$tmp/hanging/scripts/test.sh" $mode
done

# with-test-disk.py, with stand-ins for the disk tools: no disk is made. They write
# down every call. newfs_apfs notes which device has the volume, for `diskutil info`.
# Files in $DISK_INFO change what they do: no-disk and no-volume (making it fails),
# slow (attach waits while it is there), busy (detach fails), stop (detach first
# sends TERM to the process named in it).
mkdir -p "$tmp/disk/bin"
cat >"$tmp/disk/bin/hdiutil" <<'EOF'
#!/bin/sh
echo "hdiutil $*" >>"$DISK_LOG"
case "$1" in
    attach)
        [ ! -e "$DISK_INFO/no-disk" ] || { echo "hdiutil: attach failed" >&2; exit 1; }
        while [ -e "$DISK_INFO/slow" ]; do sleep 0.1; done
        echo "/dev/disk90   "
        ;;
    detach)
        [ ! -e "$DISK_INFO/stop" ] || { kill -TERM "$(cat "$DISK_INFO/stop")"; sleep 0.5; }
        [ ! -e "$DISK_INFO/busy" ] || { echo "hdiutil: resource busy" >&2; exit 16; }
        echo "removed $2" >>"$DISK_LOG"
        ;;
esac
EOF
cat >"$tmp/disk/bin/diskutil" <<'EOF'
#!/bin/sh
echo "diskutil $*" >>"$DISK_LOG"
[ "$1" = info ] || exit 0
cat "$DISK_INFO/$3" 2>/dev/null || exit 1
EOF
cat >"$tmp/disk/bin/newfs_apfs" <<'EOF'
#!/bin/sh
echo "newfs_apfs $*" >>"$DISK_LOG"
[ ! -e "$DISK_INFO/no-volume" ] || { echo "newfs_apfs: failed" >&2; exit 1; }
printf '<plist version="1.0"><dict><key>VolumeName</key><string>%s</string><key>APFSPhysicalStores</key><array><dict><key>APFSPhysicalStore</key><string>%s</string></dict></array></dict></plist>' \
    "$2" "${3##*/}" >"$DISK_INFO/$2"
EOF
chmod +x "$tmp/disk/bin/hdiutil" "$tmp/disk/bin/diskutil" "$tmp/disk/bin/newfs_apfs"
export DISK_LOG="$tmp/disk/log" DISK_INFO="$tmp/disk/info"
# Whatever the caller has set must not count here.
unset AVANEVIS_TEST_DISK AVANEVIS_PERF TEST_RUNNER_AVANEVIS_PERF AVANEVIS_TEST_FOLDER TEST_RUNNER_AVANEVIS_TEST_FOLDER

new_run() { # files in $DISK_INFO
    rm -rf "$DISK_INFO" "$tmp/disk/tmp"
    mkdir "$DISK_INFO" "$tmp/disk/tmp"
    : >"$DISK_LOG"
    for file in "$@"; do : >"$DISK_INFO/$file"; done
}

with_stand_ins() { # command
    env PATH="$tmp/disk/bin:$PATH" TMPDIR="$tmp/disk/tmp" "$@"
}

on_disk() { # case name, exit code, text, command for with-test-disk.py; after new_run
    name="$1" code="$2" text="$3"
    shift 3
    expect "with-test-disk.py: $name" "$code" "$text" with_stand_ins "$scripts/with-test-disk.py" "$@"
}

# What the disk tools were asked: the number of lines of their log with a text.
logged() { # case name, number, text
    cases=$((cases + 1))
    number="$(grep -c -e "$3" "$DISK_LOG" || true)"
    [ "$number" -ne "$2" ] || return 0
    echo "test-scripts: FAILED: with-test-disk.py: $1 ($number lines with \"$3\", expected $2)" >&2
    sed 's/^/    /' "$DISK_LOG" >&2
    failures=$((failures + 1))
}

folder_gone() { # case name
    expect "with-test-disk.py: $1" 0 gone sh -c '[ -z "$(ls -A "$1")" ] && echo gone' sh "$tmp/disk/tmp"
}

# For a disk that is removed after with-test-disk.py has ended: waits up to 20
# seconds for the folder to go, the last thing that happens.
removed_later() { # case name
    tries=0
    while [ -n "$(ls -A "$tmp/disk/tmp")" ] && [ "$tries" -lt 100 ]; do
        tries=$((tries + 1))
        sleep 0.2
    done
    logged "$1" 1 "^removed /dev/disk90$"
    folder_gone "$1, and its folder"
}

show_folder='echo "folder: ${AVANEVIS_TEST_FOLDER:-none} ${TEST_RUNNER_AVANEVIS_TEST_FOLDER:-none}."'

new_run
on_disk "the command finds the folder, also in the simulator" 0 "same avanevis-test-" \
    sh -c '[ -d "$AVANEVIS_TEST_FOLDER" ] && [ "$AVANEVIS_TEST_FOLDER" = "$TEST_RUNNER_AVANEVIS_TEST_FOLDER" ] && echo "same ${AVANEVIS_TEST_FOLDER##*/}"'
logged "the disk is mounted out of sight" 1 "diskutil mount nobrowse -mountPoint"
logged "the disk is removed after success" 1 "^removed /dev/disk90$"
folder_gone "no folder is left after success"

new_run
on_disk "the exit code is passed on" 7 ran sh -c 'echo ran; exit 7'
logged "the disk is removed after a failure" 1 "^removed /dev/disk90$"
folder_gone "no folder is left after a failure"

new_run
on_disk "stopped by TERM" 143 ran sh -c 'echo ran; kill -TERM $PPID; exec sleep 20'
logged "the disk is removed after TERM" 1 "^removed /dev/disk90$"

new_run
on_disk "a command that ignores TERM is ended" 143 ran sh -c 'trap "" TERM; echo ran; kill -TERM $PPID; exec sleep 20'
logged "its disk is removed" 1 "^removed /dev/disk90$"

new_run
on_disk "TERM while the disk is removed after a success" 143 ran sh -c 'echo ran; echo $PPID >"$DISK_INFO/stop"'
removed_later "that TERM does not stop the removal"

new_run
on_disk "killed outright" 137 ran sh -c 'echo ran; kill -KILL $PPID'
removed_later "the disk of a run that was killed is removed"

# Inside with-limit.py, as test.sh runs it.
new_run
expect "with-test-disk.py: the time limit" 124 "stopped after 2 seconds" \
    with_stand_ins "$scripts/with-limit.py" 2 "$scripts/with-test-disk.py" sleep 30
logged "the disk is removed after the time limit" 1 "^removed /dev/disk90$"
folder_gone "no folder is left after the time limit"

new_run slow
expect "with-test-disk.py: the time limit while the disk is made" 124 "stopped after 1 seconds" \
    with_stand_ins "$scripts/with-limit.py" 1 "$scripts/with-test-disk.py" sleep 30
logged "the disk is not there yet" 0 "^removed"
rm "$DISK_INFO/slow"
removed_later "a disk that comes after the run was stopped is removed"

# A folder of the caller must not reach the tests in place of a disk.
export AVANEVIS_TEST_FOLDER=/x TEST_RUNNER_AVANEVIS_TEST_FOLDER=/x
new_run no-disk
on_disk "without a disk the command runs all the same" 0 "folder: none none." sh -c "$show_folder"
on_disk "a disk that cannot be made is said" 3 "no RAM disk, the tests run on the normal disk" sh -c 'exit 3'
new_run no-volume
on_disk "a disk that cannot be formatted is not used" 0 "folder: none none." sh -c "$show_folder"
logged "and it is removed" 1 "^removed /dev/disk90$"

for setting in AVANEVIS_TEST_DISK=0 AVANEVIS_PERF=1 TEST_RUNNER_AVANEVIS_PERF=1; do
    export "$setting"
    new_run
    on_disk "with $setting the normal disk is used" 0 "folder: none none." sh -c "$show_folder"
    logged "with $setting no disk tool is called" 0 " "
    unset "${setting%%=*}"
done
unset AVANEVIS_TEST_FOLDER TEST_RUNNER_AVANEVIS_TEST_FOLDER

new_run busy
on_disk "a disk that stays is reported and the exit code kept" 5 "is still there" sh -c 'exit 5'
logged "nothing is forced" 0 "force"
rm "$DISK_INFO/busy"
removed_later "a disk that was in use is removed later"

# Somebody removed the disk, and its number now belongs to another one.
new_run
on_disk "a disk that is gone is no failure" 0 ran \
    sh -c 'echo ran; name="${AVANEVIS_TEST_FOLDER##*/}"; sed s/disk90/disk91/ "$DISK_INFO/$name" >"$DISK_INFO/new"; mv "$DISK_INFO/new" "$DISK_INFO/$name"'
logged "another disk with its number is left alone" 0 "hdiutil detach"
unset DISK_LOG DISK_INFO

fi

if [ "$part" = changed ]; then

# test.sh changed, in a small repository with a copy of the scripts and stand-ins
# that only write down what was run.
small="$tmp/changed/template"
mkdir -p "$small/scripts" "$small/App" "$small/docs" "$small/other" \
    "$small/Packages/AvaNevisKit/Sources" "$small/Packages/AvaNevisKit/Tests/AVCoreTests" "$tmp/changed/bin"
cp "$scripts/test.sh" "$scripts/common.sh" "$scripts/with-limit.py" "$scripts/with-test-disk.py" "$small/scripts"
printf '#!/bin/sh\necho scripts >>"$RAN"\n' >"$small/scripts/test-scripts.sh"
cat >"$tmp/changed/bin/swift" <<'EOF'
#!/bin/sh
case "$*" in *"--filter theOnlyModelIsTheOneOnTheDevice") echo rule >>"$RAN" ;; *) echo host >>"$RAN" ;; esac
EOF
cat >"$tmp/changed/bin/xcodebuild" <<'EOF'
#!/bin/sh
case "$*" in *AvaNevisKit-Package*) echo package >>"$RAN" ;; *) echo app >>"$RAN" ;; esac
EOF
chmod +x "$small/scripts/test-scripts.sh" "$tmp/changed/bin/swift" "$tmp/changed/bin/xcodebuild"
for file in App/View.swift App/Other.swift docs/note.md README.md other/file \
    Packages/AvaNevisKit/Sources/Code.swift Packages/AvaNevisKit/Tests/AVCoreTests/CodeTests.swift scripts/device.sh; do
    echo "$file" >"$small/$file"
done
echo 'func theOnlyModelIsTheOneOnTheDevice() {}' >"$small/Packages/AvaNevisKit/Tests/AVCoreTests/RuleTests.swift"

# A git that reads no settings of this user or Mac.
quiet_git() {
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@invalid \
        GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@invalid git "$@"
}
quiet_git -C "$small" init -q -b main
quiet_git -C "$small" add -A
quiet_git -C "$small" commit -q -m start
quiet_git -C "$small" branch base

# Makes a change in a new copy, runs `test.sh changed` and compares what ran.
changed() { # case name, parts that run, change (shell, in the repository), base
    rm -rf "$tmp/changed/repo"
    cp -R "$small" "$tmp/changed/repo"
    : >"$tmp/changed/ran"
    (cd "$tmp/changed/repo" && eval "$3")
    expect "test.sh changed: $1" 0 "ran: $2." env PATH="$tmp/changed/bin:$PATH" RAN="$tmp/changed/ran" \
        AVANEVIS_TEST_DISK=0 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
        sh -c '"$1/scripts/test.sh" changed $2 && echo "ran: $(tr "\n" " " <"$RAN" | sed "s/ $//")."' \
        sh "$tmp/changed/repo" "${4-base}"
}

everything="scripts host app package"
changed "the app" "rule app" 'echo x >>App/View.swift'
changed "a name with spaces" "rule app" 'echo x >"App/A new view.swift"'
changed "a committed change" "rule app" 'echo x >>App/View.swift && quiet_git commit -q -a -m x'
changed "a staged change that was taken back" "rule app" 'echo x >>App/View.swift && quiet_git add -A && echo App/View.swift >App/View.swift'
changed "a deletion" "rule app" 'rm App/Other.swift'
changed "package tests" "host package" 'echo x >>Packages/AvaNevisKit/Tests/AVCoreTests/CodeTests.swift'
changed "package code" "host app package" 'echo x >>Packages/AvaNevisKit/Sources/Code.swift'
changed "a rename out of the package" "host app package" 'quiet_git mv Packages/AvaNevisKit/Sources/Code.swift docs/Code.swift'
changed "another script" "scripts" 'echo "#" >>scripts/device.sh'
for name in test.sh common.sh llama.sh tinyasr.sh with-limit.py with-test-disk.py; do
    changed "$name" "$everything" "echo '#' >>scripts/$name"
done
changed "documentation" "" 'echo x >>docs/note.md && echo x >>README.md && echo x >NEW.md'
changed "nothing" "" true
expect "test.sh changed: nothing, as after a push, names the way out" 0 "test.sh changed <commit>" \
    env PATH="$tmp/changed/bin:$PATH" "$tmp/changed/repo/scripts/test.sh" changed base
changed "two kinds together" "scripts rule app" 'echo x >>App/View.swift && echo "#" >>scripts/device.sh'
changed "a path not known" "$everything" 'echo x >>other/file'
changed "a file at the root" "$everything" 'echo x >Package.swift'
changed "a name that git quotes" "$everything" 'echo x >"App/a\"b"'
changed "no upstream" "$everything" true ""
changed "a base git does not know" "$everything" true nowhere
changed "the upstream by default" "rule app" 'quiet_git branch -q --set-upstream-to=base && echo x >>App/View.swift' ""

# As from a hook of another repository, where nothing has changed.
export GIT_DIR="$small/.git" GIT_WORK_TREE="$small" GIT_INDEX_FILE="$small/.git/index"
changed "called from a git hook" "rule app" 'unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE && echo x >>App/View.swift'
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

# The test that reads the app's sources: a filter that matches nothing would pass.
rm "$tmp/changed/repo/Packages/AvaNevisKit/Tests/AVCoreTests/RuleTests.swift"
quiet_git -C "$tmp/changed/repo" commit -q -a -m x
echo x >>"$tmp/changed/repo/App/Other.swift"
expect "test.sh changed: the test of the app's sources is missing" 1 "no package test is called" \
    env PATH="$tmp/changed/bin:$PATH" RAN="$tmp/changed/ran" AVANEVIS_TEST_DISK=0 "$tmp/changed/repo/scripts/test.sh" changed HEAD
rule="$(sed -n 's/^APP_SOURCES_TEST=//p' "$scripts/test.sh")"
expect "test.sh: the package has the test of the app's sources" 0 "func ${rule:-missing}()" \
    grep -rhF --include='*.swift' "func ${rule:-missing}()" "$scripts/../Packages/AvaNevisKit/Tests"

fi

if [ "$part" = llama ]; then

# llama.sh in a small repository, with a small package of the same form and that
# package's size and SHA-256 in place of the real ones.
repo="$tmp/llama repo"
mkdir -p "$repo/scripts" "$repo/build" "$repo/Packages/LlamaKit/Simulator" "$tmp/bin"
official="$tmp/official/build-apple/llama.xcframework"
mkdir -p "$official/ios-arm64/llama.framework/Headers"
echo 'int shown(void);' >"$official/ios-arm64/llama.framework/Headers/llama.h"
echo "the program for the iPhone" >"$official/ios-arm64/llama.framework/llama"
echo '<plist version="1.0"><dict><key>DTPlatformName</key><string>iphoneos</string></dict></plist>' >"$official/ios-arm64/llama.framework/Info.plist"
echo '<plist version="1.0"><dict><key>AvailableLibraries</key><array/></dict></plist>' >"$official/Info.plist"
printf '#include <llama.h>\nint shown(void) { return 1; }\n' >"$repo/Packages/LlamaKit/Simulator/stub.c"
(cd "$tmp/official" && zip -q -r "$tmp/small.zip" build-apple)
sed -e "s/^SIZE=.*/SIZE=$(stat -f %z "$tmp/small.zip")/" \
    -e "s/^SHA256=.*/SHA256=$(shasum -a 256 <"$tmp/small.zip" | cut -d ' ' -f 1)/" "$scripts/llama.sh" >"$repo/scripts/llama.sh"
chmod +x "$repo/scripts/llama.sh"
zip="$repo/build/$(sed -n 's/^VERSION=//p' "$scripts/llama.sh" | sed 's/.*/llama-&-xcframework.zip/')"
folder="$repo/Packages/LlamaKit/Frameworks"
# Stands for the network: gives the file named in $SERVED.
cat >"$tmp/bin/curl" <<'EOF'
#!/bin/sh
echo "$*" >>"$CURL_LOG"
while [ "$1" != --output ]; do shift; done
[ -z "${SLOW:-}" ] || { : >"$SLOW"; exec sleep 20; }
cp "$SERVED" "$2"
EOF
chmod +x "$tmp/bin/curl"
export CURL_LOG="$tmp/curl.log" SERVED="$tmp/small.zip"
: >"$CURL_LOG"
run_llama() { env PATH="$tmp/bin:$PATH" "$repo/scripts/llama.sh"; }

# Same size, one byte different.
python3 -c 'import sys; d = bytearray(open(sys.argv[1], "rb").read()); d[40] ^= 1; open(sys.argv[2], "wb").write(d)' "$tmp/small.zip" "$tmp/changed.zip"
cp "$tmp/changed.zip" "$zip"
expect "llama.sh refuses a changed package" 1 "Nothing was unpacked" run_llama
expect "llama.sh leaves nothing of a changed package" 0 "0 left" sh -c 'echo "$(ls -A "$1" | wc -l | tr -d " ") left"' sh "$folder"
rm "$zip"
SERVED="$tmp/changed.zip"
expect "llama.sh refuses a changed download" 1 "Nothing was unpacked" run_llama
expect "llama.sh does not keep a changed download" 0 gone sh -c '[ ! -e "$1" ] && echo gone' sh "$zip"
SERVED="$tmp/small.zip"
expect "llama.sh downloads the package" 0 "downloading" run_llama
expect "llama.sh: the iPhone's part is the official one" 0 "same" sh -c 'cmp "$1" "$2" && echo same' sh "$official/ios-arm64/llama.framework/llama" "$folder/llama.xcframework/ios-arm64/llama.framework/llama"
simulator="$folder/llama.xcframework/ios-arm64_x86_64-simulator/llama.framework"
expect "llama.sh: the simulator's part is for the simulator" 0 "platform 7" sh -c 'xcrun otool -l "$1" | sed "s/  */ /g"' sh "$simulator/llama"
expect "llama.sh: Xcode finds the simulator's part" 0 '"simulator"' plutil -p "$folder/llama.xcframework/Info.plist"
: >"$CURL_LOG"
expect "llama.sh says nothing when all is there" 0 "0 bytes" sh -c 'echo "$("$1" 2>&1 | wc -c | tr -d " ") bytes"' sh "$repo/scripts/llama.sh"
echo '// changed' >>"$repo/Packages/LlamaKit/Simulator/stub.c"
expect "llama.sh builds again for another stand-in" 0 "unpacking" run_llama
rm -rf "$folder"
expect "llama.sh twice at the same time works once" 0 "both, 1 unpacked" sh -c '"$1" >"$2" & one=$!; "$1" >>"$2" && wait $one && echo "both, $(grep -c unpacking "$2") unpacked"' sh "$repo/scripts/llama.sh" "$tmp/twice"
expect "llama.sh twice leaves one result" 0 "llama.xcframework made-from.txt." sh -c 'echo "$(ls -A "$1" | tr "\n" " " | sed "s/ $//")."' sh "$folder"
expect "llama.sh twice does not nest" 0 "whole" sh -c '[ ! -e "$1/llama.xcframework/llama.xcframework" ] && [ -f "$1/llama.xcframework/Info.plist" ] && echo whole' sh "$folder"
# Killed in the middle, with its lock and its folder left behind.
rm -rf "$folder"
mv "$zip" "$tmp/kept.zip"
SLOW="$tmp/slow" run_llama >/dev/null 2>&1 &
tries=0
while [ ! -e "$tmp/slow" ] && [ "$tries" -lt 200 ]; do sleep 0.05; tries=$((tries + 1)); done
expect "llama.sh reaches the download before it is killed" 0 started sh -c '[ -e "$1" ] && echo started' sh "$tmp/slow"
pkill -KILL -f "$repo/scripts/llama.sh"
mv "$tmp/kept.zip" "$zip"
expect "llama.sh goes on after a run that was killed" 0 "unpacking" python3 "$scripts/with-limit.py" 10 "$repo/scripts/llama.sh"
expect "llama.sh clears what a killed run left" 0 "llama.xcframework made-from.txt." sh -c 'echo "$(ls -A "$1" | tr "\n" " " | sed "s/ $//")."' sh "$folder"
expect "llama.sh does not take a half made result for a whole one" 1 "llama:" sh -c 'rm "$1/made-from.txt"; echo x >"$2"; "$3"' sh "$folder" "$zip" "$repo/scripts/llama.sh"
: >"$CURL_LOG"
expect "llama.sh does not download what is in build" 0 "0 downloads" sh -c 'echo "$(wc -l <"$1" | tr -d " ") downloads"' sh "$CURL_LOG"

fi

if [ "$part" = tinyasr ]; then

# tinyasr.sh in small repositories, with two small files as the source, and stand-ins for
# the network, Rust and Xcode.
served="$tmp/served"
mkdir -p "$served/src" "$served/include" "$tmp/changed-source" "$tmp/bin"
echo 'pub fn shown() {}' >"$served/src/lib.rs"
echo 'int shown(void);' >"$served/include/tinyasr.h"
(cd "$served" && shasum -a 256 include/tinyasr.h src/lib.rs) >"$tmp/source.sha256"
cp -R "$served/." "$tmp/changed-source"
echo '// changed' >>"$tmp/changed-source/src/lib.rs"
cat >"$tmp/bin/curl" <<'EOF'
#!/bin/sh
echo download >>"$CURL_LOG"
[ -z "${SLOW:-}" ] || { : >"$SLOW"; exec sleep 20; }
cp -R "$SERVED/." .
EOF
cat >"$tmp/bin/rustc" <<'EOF'
#!/bin/sh
for target; do :; done
[ "$target" = "${NO_TARGET:-}" ] && echo /nowhere || echo /
EOF
cat >"$tmp/bin/cargo" <<'EOF'
#!/bin/sh
ls -A >"$CARGO_SAW"
folder="${CARGO_BUILD_TARGET_DIR:-target}"
previous=""
for word; do [ "$previous" != --target-dir ] || folder="$word"; previous="$word"; done
while [ $# -gt 0 ]; do
    [ "$1" != --target ] || { mkdir -p "$folder/$2/release"; echo "$2" >"$folder/$2/release/libtinyasr.a"; }
    shift
done
EOF
cat >"$tmp/bin/xcodebuild" <<'EOF'
#!/bin/sh
while [ "$1" != -output ]; do [ "$1" != -library ] || cat "$2" || exit 1; shift; done >"$XCODE_SAW"
mkdir "$2" && echo made >"$2/Info.plist"
EOF
chmod +x "$tmp/bin/"*
export SERVED="$served" CARGO_SAW="$tmp/cargo" XCODE_SAW="$tmp/xcode" CURL_LOG="$tmp/curl.log"

# A new repository for a case, as after a clone.
new_repo() { # name
    repo="$tmp/$1 repo"
    mkdir -p "$repo/scripts" "$repo/Packages/TinyASRKit"
    cp "$scripts/tinyasr.sh" "$repo/scripts/"
    cp "$tmp/source.sha256" "$repo/Packages/TinyASRKit/"
    source="$repo/build/tinyasr-$(sed -n 's/^REVISION=//p' "$scripts/tinyasr.sh")"
    folder="$repo/Packages/TinyASRKit/Frameworks"
    : >"$CURL_LOG"
}
run_tinyasr() { env PATH="$tmp/bin:$PATH" "$repo/scripts/tinyasr.sh"; }
downloads() { expect "$1" 0 "$2 downloads" sh -c 'echo "$(wc -l <"$1" | tr -d " ") downloads"' sh "$CURL_LOG"; }
only_the_result() { expect "$1" 0 "made-from.txt tinyasr.xcframework." sh -c 'echo "$(ls -A "$1" | tr "\n" " " | sed "s/ $//")."' sh "$folder"; }

new_repo "no rust"
expect "tinyasr.sh says that Rust is missing" 1 "cargo is missing" env PATH=/usr/bin:/bin CARGO_HOME=/nowhere "$repo/scripts/tinyasr.sh"
expect "tinyasr.sh says which part of Rust is missing" 1 "rustup target add aarch64-apple-ios aarch64-apple-ios-sim" \
    env NO_TARGET=aarch64-apple-ios-sim PATH="$tmp/bin:$PATH" "$repo/scripts/tinyasr.sh"
downloads "tinyasr.sh downloads nothing before that" 0

new_repo changed
expect "tinyasr.sh refuses a changed download" 1 "Nothing was built" env SERVED="$tmp/changed-source" PATH="$tmp/bin:$PATH" "$repo/scripts/tinyasr.sh"
expect "tinyasr.sh does not keep a changed download" 0 gone sh -c '[ ! -e "$1" ] && [ -z "$(ls -A "$2")" ] && echo gone' sh "$source" "$folder"

new_repo whole
expect "tinyasr.sh builds what it downloads" 0 "building" run_tinyasr
expect "tinyasr.sh builds for the iPhone, the simulator and the Mac" 0 "aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin." \
    sh -c 'echo "$(tr "\n" " " <"$1" | sed "s/ $//")."' sh "$XCODE_SAW"
only_the_result "tinyasr.sh leaves the result and nothing else"
new_repo "other target folder"
expect "tinyasr.sh finds what it built when cargo is set to another folder" 0 "building" \
    env CARGO_BUILD_TARGET_DIR="$tmp/elsewhere" PATH="$tmp/bin:$PATH" "$repo/scripts/tinyasr.sh"
only_the_result "tinyasr.sh leaves the result there too"
expect "tinyasr.sh says nothing when all is there, and needs no Rust" 0 "0 bytes" \
    env PATH=/usr/bin:/bin CARGO_HOME=/nowhere sh -c 'echo "$("$1" 2>&1 | wc -c | tr -d " ") bytes"' sh "$repo/scripts/tinyasr.sh"

new_repo "source in build"
mkdir -p "$source"
cp -R "$served/." "$source"
# cargo would run it.
echo 'fn main() {}' >"$source/build.rs"
expect "tinyasr.sh builds from the source in build" 0 "building" run_tinyasr
downloads "tinyasr.sh does not download what is in build" 0
expect "tinyasr.sh gives cargo only the files it checked" 0 "include src." sh -c 'echo "$(tr "\n" " " <"$1" | sed "s/ $//")."' sh "$CARGO_SAW"

new_repo "changed source in build"
mkdir -p "$source"
cp -R "$tmp/changed-source/." "$source"
expect "tinyasr.sh refuses a changed source in build" 1 "Delete it to download it again" run_tinyasr

new_repo twice
expect "tinyasr.sh twice at the same time works once" 0 "both, 1 built" env PATH="$tmp/bin:$PATH" \
    sh -c '"$1" >"$2" & one=$!; "$1" >>"$2" && wait $one && echo "both, $(grep -c building "$2") built"' sh "$repo/scripts/tinyasr.sh" "$tmp/twice"

# Killed in the middle, with its lock and its folder left behind.
new_repo killed
SLOW="$tmp/slow" run_tinyasr >/dev/null 2>&1 &
tries=0
while [ ! -e "$tmp/slow" ] && [ "$tries" -lt 200 ]; do sleep 0.05; tries=$((tries + 1)); done
expect "tinyasr.sh reaches the download before it is killed" 0 started sh -c '[ -e "$1" ] && echo started' sh "$tmp/slow"
pkill -KILL -f "$repo/scripts/tinyasr.sh"
expect "tinyasr.sh goes on after a run that was killed" 0 "building" env PATH="$tmp/bin:$PATH" python3 "$scripts/with-limit.py" 10 "$repo/scripts/tinyasr.sh"
only_the_result "tinyasr.sh clears what a killed run left"

fi

expect "test-scripts.sh: the caller's git index was not touched" 0 untouched \
    sh -c '[ ! -e "$1" ] && echo untouched' sh "$tmp/index of the caller"

echo "test-scripts: $((cases - failures)) of $cases cases passed ($part)"
[ "$failures" -eq 0 ]
