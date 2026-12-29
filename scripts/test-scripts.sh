#!/bin/sh
# Tests check-bundle.sh, build.sh and test.sh, with small apps made in a temporary
# folder and stand-ins for the tools. It takes seconds and builds nothing of ours.
#
#   scripts/test-scripts.sh
#
# Exit 0: every case passed.
set -eu
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
scripts="$(cd "$(dirname "$0")" && pwd)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
src="$tmp/src"
mkdir "$src"

failures=0
cases=0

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

# build.sh, with an xcodebuild that only succeeds.
mkdir "$tmp/bin"
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/xcodebuild"
chmod +x "$tmp/bin/xcodebuild"

# Puts an app of one configuration into the build folder of a case.
built() { # case name, configuration, "clean" or "dirty"
    product="$tmp/$1/derived data/Build/Products/$2-iphonesimulator/AvaNevis.app"
    mkdir -p "$product"
    cp "$src/clean" "$product/AvaNevis"
    [ "$3" = clean ] || mkdir "$product/LuxTtsG2pResources.bundle"
}

build() { # case name, exit code, text, arguments of build.sh
    name="$1" code="$2" text="$3"
    shift 3
    expect "build.sh: $name $*" "$code" "$text" env PATH="$tmp/bin:$PATH" \
        AVANEVIS_DERIVED_DATA="$tmp/$name/derived data" "$scripts/build.sh" "$@"
}

built default Debug clean
build default 0 "$ok"

built release Debug dirty
built release Release clean
build release 0 "$ok" -configuration Release

built release-dirty Debug clean
built release-dirty Release dirty
build release-dirty 1 "$parts" -configuration Release

built last Release dirty
built last Debug clean
build last 0 "$ok" -configuration Release -configuration Debug

built no-release Debug clean
build no-release 1 "no app at" -configuration Release

build nothing-built 1 "no app at"

# The app would be elsewhere, and this one is an old one.
built elsewhere Debug clean
for argument in SYMROOT=/x BUILD_DIR=/x CONFIGURATION_BUILD_DIR=/x 'SYMROOT[sdk=iphonesimulator*]=/x' -derivedDataPath; do
    build elsewhere 2 "does not look for it" "$argument" /x
done
for argument in CONFIGURATION=Release EFFECTIVE_PLATFORM_NAME=-x DEPLOYMENT_LOCATION=YES; do
    build elsewhere 2 "does not look for it" "$argument"
done
for argument in PRODUCT_NAME=x 'PRODUCT_NAME[sdk=*]=x' TARGET_NAME=x WRAPPER_NAME=x.app WRAPPER_SUFFIX=.x WRAPPER_EXTENSION=x FULL_PRODUCT_NAME=x.app; do
    build elsewhere 2 "another name" "$argument"
done
for argument in -sdk SDKROOT=iphoneos 'SDKROOT[arch=*]=iphoneos'; do
    build elsewhere 2 "another platform" "$argument"
done
build elsewhere 2 "any build setting" -xcconfig /x
for argument in -destination -scheme -target -alltargets -project -workspace; do
    build elsewhere 2 "chooses what is built" "$argument" x
done
for argument in -n -dry-run -showBuildSettings -showBuildSettingsForIndex -showdestinations -showsdks -showTestPlans -list -version -usage -help -license -checkFirstLaunchStatus; do
    build elsewhere 2 "builds nothing" "$argument"
done
build elsewhere 0 "$ok" OBJROOT=/x ARCHS=arm64 -arch arm64 -destination-timeout 60 -showBuildTimingSummary

# build.sh asks for this Mac's processor, and a caller's choice counts.
mkdir -p "$tmp/archs/bin"
printf '#!/bin/sh\necho "$*" >"%s"\n' "$tmp/archs/arguments" >"$tmp/archs/bin/xcodebuild"
chmod +x "$tmp/archs/bin/xcodebuild"
built archs Debug clean
asked() { # case name, text in xcodebuild's arguments, arguments of build.sh
    name="$1" text="$2"
    shift 2
    expect "build.sh: $name" 0 "$text" sh -c 'arguments="$1"; shift; "$@" >/dev/null && cat "$arguments"' sh "$tmp/archs/arguments" \
        env PATH="$tmp/archs/bin:$PATH" AVANEVIS_DERIVED_DATA="$tmp/archs/derived data" "$scripts/build.sh" "$@"
}
asked "one processor" "ARCHS=$(uname -m) -quiet"
asked "a caller's ARCHS comes later and counts" "ARCHS=$(uname -m) ARCHS=x86_64" ARCHS=x86_64
asked "with -arch no other one is named" "iOS Simulator -arch x86_64" -arch x86_64

# test.sh, with tests of the scripts that hang.
mkdir -p "$tmp/hanging/scripts" "$tmp/hanging/bin"
cp "$scripts/test.sh" "$scripts/common.sh" "$scripts/with-limit.py" "$scripts/with-test-disk.py" "$tmp/hanging/scripts"
printf '#!/bin/sh\nsleep 20\n' >"$tmp/hanging/scripts/test-scripts.sh"
printf '#!/bin/sh\nexit 0\n' >"$tmp/hanging/bin/swift"
chmod +x "$tmp/hanging/scripts/test-scripts.sh" "$tmp/hanging/bin/swift"
expect "test.sh stops tests of the scripts that hang" 124 "" env PATH="$tmp/hanging/bin:$PATH" \
    AVANEVIS_TIME_LIMIT=1 "$tmp/hanging/scripts/test.sh" host

# with-test-disk.py, with stand-ins for the disk tools: no disk is made. They write
# down every call, and `hdiutil info` and `diskutil info` answer from files.
mkdir -p "$tmp/disk/bin"
cat >"$tmp/disk/bin/hdiutil" <<'EOF'
#!/bin/sh
echo "hdiutil $*" >>"$DISK_LOG"
case "$1" in
    attach) [ "${ATTACH_FAILS:-}" != 1 ] || { echo "hdiutil: attach failed" >&2; exit 1; }; echo "/dev/disk90   " ;;
    detach) [ "${DETACH_FAILS:-}" != 1 ] || { echo "hdiutil: resource busy" >&2; exit 16; } ;;
    info) cat "$DISK_INFO/images" 2>/dev/null || echo '<plist version="1.0"><dict><key>images</key><array/></dict></plist>' ;;
esac
EOF
cat >"$tmp/disk/bin/diskutil" <<'EOF'
#!/bin/sh
echo "diskutil $*" >>"$DISK_LOG"
[ "$1" = info ] || exit 0
cat "$DISK_INFO/${3##*/}" 2>/dev/null || exit 1
EOF
printf '#!/bin/sh\necho "newfs_apfs $*" >>"$DISK_LOG"\n' >"$tmp/disk/bin/newfs_apfs"
chmod +x "$tmp/disk/bin/hdiutil" "$tmp/disk/bin/diskutil" "$tmp/disk/bin/newfs_apfs"
export DISK_LOG="$tmp/disk/log" DISK_INFO="$tmp/disk/info"
# Whatever the caller has set must not count here.
unset AVANEVIS_TEST_DISK ATTACH_FAILS DETACH_FAILS

new_run() {
    rm -rf "$DISK_INFO" "$tmp/disk/tmp"
    mkdir "$DISK_INFO" "$tmp/disk/tmp"
    : >"$DISK_LOG"
}

with_stand_ins() { # command
    env PATH="$tmp/disk/bin:$PATH" TMPDIR="$tmp/disk/tmp" "$@"
}

on_disk() { # case name, exit code, text, command for with-test-disk.py
    name="$1" code="$2" text="$3"
    shift 3
    new_run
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

on_disk "the command finds the folder, also in the simulator" 0 "same avanevis-test-" \
    sh -c '[ -d "$AVANEVIS_TEST_FOLDER" ] && [ "$AVANEVIS_TEST_FOLDER" = "$TEST_RUNNER_AVANEVIS_TEST_FOLDER" ] && echo "same ${AVANEVIS_TEST_FOLDER##*/}"'
logged "the disk is mounted out of sight" 1 "diskutil mount nobrowse -mountPoint"
logged "the disk is removed after success" 1 "hdiutil detach /dev/disk90"
folder_gone "no folder is left after success"

on_disk "the exit code is passed on" 7 ran sh -c 'echo ran; exit 7'
logged "the disk is removed after a failure" 1 "hdiutil detach /dev/disk90"
folder_gone "no folder is left after a failure"

on_disk "stopped by TERM" 143 ran sh -c 'echo ran; kill -TERM $PPID; exec sleep 20'
logged "the disk is removed after TERM" 1 "hdiutil detach /dev/disk90"

on_disk "a command that ignores TERM is ended" 143 ran sh -c 'trap "" TERM; echo ran; kill -TERM $PPID; exec sleep 20'
logged "the disk is removed from under it" 1 "hdiutil detach /dev/disk90"

# Inside with-limit.py, as test.sh runs it.
new_run
expect "with-test-disk.py: the time limit" 124 "stopped after 2 seconds" \
    with_stand_ins "$scripts/with-limit.py" 2 "$scripts/with-test-disk.py" sleep 30
logged "the disk is removed after the time limit" 1 "hdiutil detach /dev/disk90"
folder_gone "no folder is left after the time limit"

export ATTACH_FAILS=1
on_disk "without a disk the command runs all the same" 0 "folder: none" sh -c 'echo "folder: ${AVANEVIS_TEST_FOLDER:-none}"'
on_disk "a disk that cannot be made is said" 3 "no RAM disk, the tests run on the normal disk" sh -c 'exit 3'
unset ATTACH_FAILS

export AVANEVIS_TEST_DISK=0
on_disk "switched off" 0 "folder: none" sh -c 'echo "folder: ${AVANEVIS_TEST_FOLDER:-none}"'
logged "switched off, no disk tool is called" 0 " "
unset AVANEVIS_TEST_DISK

export DETACH_FAILS=1
on_disk "a disk that stays is reported and the exit code kept" 5 "is still there" sh -c 'exit 5'
logged "removing it was forced in the end" 1 "hdiutil detach /dev/disk90 -force"
unset DETACH_FAILS

# Disks that are there at the start. Of five, only one is ours and left over.
image() { # image path, devices
    printf '<dict><key>image-path</key><string>%s</string><key>system-entities</key><array>' "$1"
    shift
    for device in "$@"; do printf '<dict><key>dev-entry</key><string>/dev/%s</string></dict>' "$device"; done
    printf '</array></dict>'
}
volume() { # device, volume name, physical disk
    printf '<plist version="1.0"><dict><key>VolumeName</key><string>%s</string><key>APFSPhysicalStores</key><array><dict><key>APFSPhysicalStore</key><string>%s</string></dict></array></dict></plist>' \
        "$2" "$3" >"$DISK_INFO/$1"
}
new_run
{
    printf '<plist version="1.0"><dict><key>images</key><array>'
    image ram://100 disk20 disk21s1
    image ram://100 disk30 disk31s1
    image ram://100 disk40 disk41s1
    image /some/file.dmg disk50 disk51s1
    image ram://100 disk60 disk61s1
    printf '</array></dict></plist>'
} >"$DISK_INFO/images"
# No process has this number.
volume disk21s1 avanevis-test-99999999-0a1b disk20
# The process of this one runs.
volume disk31s1 "avanevis-test-$$-0a1b" disk30
volume disk41s1 Untitled disk40
volume disk51s1 avanevis-test-99999999-0a1b disk50
# Its disk is not a part of the image.
volume disk61s1 avanevis-test-99999999-0a1b disk0
expect "with-test-disk.py: a disk left over is looked for" 0 ran with_stand_ins "$scripts/with-test-disk.py" echo ran
logged "the disk of a run that is gone is removed" 1 "hdiutil detach /dev/disk20$"
logged "and no other but this run's own" 2 "hdiutil detach"
unset DISK_LOG DISK_INFO

# test.sh changed, in a small repository with a copy of the scripts and stand-ins
# that only write down what was run.
small="$tmp/changed/template"
mkdir -p "$small/scripts" "$small/App" "$small/docs" "$small/.agents" "$small/other" \
    "$small/Packages/AvaNevisKit/Sources" "$small/Packages/AvaNevisKit/Tests/AVCoreTests" "$tmp/changed/bin"
cp "$scripts/test.sh" "$scripts/common.sh" "$scripts/with-limit.py" "$scripts/with-test-disk.py" "$small/scripts"
printf '#!/bin/sh\necho scripts >>"$RAN"\n' >"$small/scripts/test-scripts.sh"
printf '#!/bin/sh\necho host >>"$RAN"\n' >"$tmp/changed/bin/swift"
cat >"$tmp/changed/bin/xcodebuild" <<'EOF'
#!/bin/sh
case "$*" in *AvaNevisKit-Package*) echo package >>"$RAN" ;; *) echo app >>"$RAN" ;; esac
EOF
chmod +x "$small/scripts/test-scripts.sh" "$tmp/changed/bin/swift" "$tmp/changed/bin/xcodebuild"
for file in App/View.swift App/Other.swift docs/note.md .agents/skill README.md other/file \
    Packages/AvaNevisKit/Sources/Code.swift Packages/AvaNevisKit/Tests/AVCoreTests/CodeTests.swift scripts/device.sh; do
    echo "$file" >"$small/$file"
done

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
changed "the app" "app" 'echo x >>App/View.swift'
changed "a name with spaces" "app" 'echo x >"App/A new view.swift"'
changed "a committed change" "app" 'echo x >>App/View.swift && quiet_git commit -q -a -m x'
changed "a staged change that was taken back" "app" 'echo x >>App/View.swift && quiet_git add -A && echo App/View.swift >App/View.swift'
changed "a deletion" "app" 'rm App/Other.swift'
changed "package tests" "host package" 'echo x >>Packages/AvaNevisKit/Tests/AVCoreTests/CodeTests.swift'
changed "package code" "host app package" 'echo x >>Packages/AvaNevisKit/Sources/Code.swift'
changed "a rename out of the package" "host app package" 'quiet_git mv Packages/AvaNevisKit/Sources/Code.swift docs/Code.swift'
changed "another script" "scripts" 'echo "#" >>scripts/device.sh'
for name in test.sh common.sh with-limit.py with-test-disk.py; do
    changed "$name" "$everything" "echo '#' >>scripts/$name"
done
changed "documentation" "" 'echo x >>docs/note.md && echo x >>README.md && echo x >>.agents/skill && echo x >NEW.md'
changed "nothing" "" true
changed "two kinds together" "scripts app" 'echo x >>App/View.swift && echo "#" >>scripts/device.sh'
changed "a path not known" "$everything" 'echo x >>other/file'
changed "a file at the root" "$everything" 'echo x >Package.swift'
changed "a name that git quotes" "$everything" 'echo x >"App/a\"b"'
changed "no upstream" "$everything" true ""
changed "a base git does not know" "$everything" true nowhere
changed "the upstream by default" "app" 'quiet_git branch -q --set-upstream-to=base && echo x >>App/View.swift' ""

echo "test-scripts: $((cases - failures)) of $cases cases passed"
[ "$failures" -eq 0 ]
