#!/bin/sh
# Runs the tests.
#
#   scripts/test.sh            everything: package tests on this Mac, then the
#                              app and package tests in the iOS simulator
#   scripts/test.sh host       package tests on this Mac only (fast, no simulator)
#
# Both of these run scripts/test-scripts.sh, the tests of these scripts, first.
#
#   scripts/test.sh changed [base]
#                              only what the changes since `base` can affect
#                              (default: the upstream branch), with what is
#                              staged, changed or new here. It does not replace
#                              the full run before a phase or release ends.
#                              After a push nothing differs from upstream: name
#                              the commit from before your work.
#   scripts/test.sh host AVCaptureTests
#                              one test target or suite (a `swift test --filter`)
#   scripts/test.sh sim        simulator only
#   scripts/test.sh sim -only-testing:AVCaptureTests/DiskTests
#                              chosen tests: only the half they belong to runs
#
# AVANEVIS_SIMULATOR     simulator name (default: iPhone 18 Pro Max)
# AVANEVIS_DERIVED_DATA  where build products go (default: build/DerivedData)
# AVANEVIS_TIME_LIMIT    seconds before a build or test command that hangs is
#                        stopped, exit code 124 (default: 1800)
# AVANEVIS_TEST_DISK     0: the package tests use the normal disk, not a RAM disk
#                        (scripts/with-test-disk.py); AVANEVIS_PERF does the same
#
# Neither run proves anything about real audio, models, memory or background
# behaviour. Those need a device.
set -eu
. "$(dirname "$0")/common.sh"

# The one package test that reads the sources in App/: they must not name Apple's
# model that runs on a server.
APP_SOURCES_TEST=theOnlyModelIsTheOneOnTheDevice

mode="${1:-all}"
[ $# -gt 0 ] && shift

# Runs a command of the package's tests with their folders on a RAM disk, within
# the time limit.
package_tests() {
    need_libraries || return
    limited python3 "$REPO_ROOT/scripts/with-test-disk.py" "$@"
}

run_host() {
    if [ $# -gt 0 ]; then
        package_tests swift test --package-path "$PACKAGE_DIR" --disable-keychain --disable-index-store --filter "$1"
    else
        package_tests swift test --package-path "$PACKAGE_DIR" --disable-keychain --disable-index-store
    fi
}

# A filter that matches nothing passes, so the test has to be there.
run_app_sources_test() {
    if ! grep -rqF --include='*.swift' "func $APP_SOURCES_TEST()" "$PACKAGE_DIR/Tests"; then
        echo "test.sh: no package test is called $APP_SOURCES_TEST any more. It checks the sources in App/: put its new name into scripts/test.sh" >&2
        exit 1
    fi
    run_host "$APP_SOURCES_TEST"
}

# Prints which half of the simulator run a test filter belongs to: "package" or
# "app". Prints nothing for any other argument.
half_of() {
    case "$1" in
        -only-testing:*|-skip-testing:*) ;;
        *) return 0 ;;
    esac
    target="${1#*:}"
    target="${target%%/*}"
    if [ -n "$target" ] && [ -d "$PACKAGE_DIR/Tests/$target" ]; then
        echo package
    elif [ "$target" = AvaNevisTests ]; then
        echo app
    else
        echo "test.sh: no test target \"$target\" (in $1)" >&2
        return 1
    fi
}

run_sim() {
    # A filter names tests of one half only; the other half would fail on it.
    # With -only-testing, run just the halves that are named.
    app=""
    package=""
    for argument in "$@"; do
        half="$(half_of "$argument")" || exit 2
        case "$argument" in
            -only-testing:*) if [ "$half" = app ]; then app=1; else package=1; fi ;;
        esac
    done
    if [ -z "$app$package" ]; then app=1; package=1; fi
    if [ -n "$app" ]; then run_sim_half app "$@"; fi
    if [ -n "$package" ]; then run_sim_half package "$@"; fi
}

run_sim_half() {
    wanted="$1"
    shift
    # Leaves out the filters of the other half and keeps every other argument.
    for argument in "$@"; do
        shift
        half="$(half_of "$argument")"
        if [ -z "$half" ] || [ "$half" = "$wanted" ]; then set -- "$@" "$argument"; fi
    done
    if [ "$wanted" = app ]; then
        # The app's own tests. As in build.sh, not with the app of an earlier build: Xcode does
        # not copy a new resource of a module into an app that is there.
        rm -rf "$DERIVED_DATA/Build/Products/Debug-iphonesimulator/AvaNevis.app"
        xcode test -destination "platform=iOS Simulator,name=$SIMULATOR" "$@"
        return
    fi
    # The package's tests, on iOS this time. All of them: leaving out the targets
    # without code for iOS only would save a few seconds of about four minutes.
    # Xcode does not copy a new resource of a module into a test bundle that is there from
    # an earlier run. Only the bundles are put together again, nothing is compiled for it.
    rm -rf "$DERIVED_DATA-package/Build/Products/Debug-iphonesimulator/"*.xctest
    # No subshell around it: with-limit.py stops the run when this script is stopped.
    package_tests sh -c 'cd "$1" && shift && exec "$@"' sh "$PACKAGE_DIR" xcodebuild test -quiet \
        -scheme AvaNevisKit-Package \
        -destination "platform=iOS Simulator,name=$SIMULATOR" \
        -derivedDataPath "$DERIVED_DATA-package" \
        -packageAuthorizationProvider netrc \
        -skipPackageUpdates \
        CODE_SIGNING_ALLOWED=NO \
        COMPILER_INDEX_STORE_ENABLE=NO "$@"
}

# Every file that differs from where this branch left `base`, committed or not,
# one to a line. A rename gives the old name and the new one.
changed_files() { # base
    start="$(git -C "$REPO_ROOT" merge-base "$1" HEAD)" &&
        git -C "$REPO_ROOT" -c core.quotePath=false diff --name-only --no-renames "$start" -- &&
        git -C "$REPO_ROOT" -c core.quotePath=false diff --name-only --no-renames --cached "$start" -- &&
        git -C "$REPO_ROOT" -c core.quotePath=false ls-files --others --exclude-standard
}

# Notes that a part has to run, and the first reason for it.
need() { # part (scripts, host, app or package), reason
    eval "[ -n \"\$why_$1\" ] || why_$1=\$2"
}

need_tests() { # reason
    need host "$1"
    need app "$1"
    need package "$1"
}

need_everything() { # reason
    need scripts "$1"
    need_tests "$1"
}

what_runs_for() { # file
    case "$1" in
        App/*) need app "$1" ;;
        Packages/AvaNevisKit/Tests/*) need host "$1"; need package "$1" ;;
        Packages/*) need_tests "$1" ;;
        scripts/test.sh|scripts/common.sh|scripts/llama.sh|scripts/tinyasr.sh|scripts/with-limit.py|scripts/with-test-disk.py) need_everything "$1" ;;
        scripts/*) need scripts "$1" ;;
        docs/*|.agents/*) ;;
        */*) need_everything "$1, a path this script does not know" ;;
        *.md) ;;
        # Also a name that git puts in quotes.
        *) need_everything "$1, a path this script does not know" ;;
    esac
}

run_changed() {
    why_scripts="" why_host="" why_app="" why_package=""
    base="${1:-}"
    [ -n "$base" ] || base="$(git -C "$REPO_ROOT" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null)" || base=""
    if [ -z "$base" ]; then
        need_everything "this branch has no upstream to compare with"
    elif files="$(changed_files "$base")"; then
        while IFS= read -r file; do
            [ -z "$file" ] || what_runs_for "$file"
        done <<EOF
$files
EOF
    else
        need_everything "git could not say what changed since $base"
    fi

    if [ -z "$why_scripts$why_host$why_app$why_package" ]; then
        if [ -n "$files" ]; then
            echo "test.sh: nothing to run: only documentation changed since $base"
        else
            echo "test.sh: nothing to run: nothing differs from $base. For work that is already pushed, name the commit before it: scripts/test.sh changed <commit>"
        fi
        return
    fi
    [ -z "$why_scripts" ] || echo "test.sh: script tests, for $why_scripts"
    [ -z "$why_host" ] || echo "test.sh: package tests on this Mac, for $why_host"
    [ -z "$why_app" ] || echo "test.sh: app tests in the simulator and the package test that reads the app's sources, for $why_app"
    [ -z "$why_package" ] || echo "test.sh: package tests in the simulator, for $why_package"
    echo "test.sh: this does not replace the full run (scripts/test.sh) before a phase or release ends"
    [ -z "$why_scripts" ] || limited "$REPO_ROOT/scripts/test-scripts.sh"
    if [ -n "$why_host" ]; then run_host; elif [ -n "$why_app" ]; then run_app_sources_test; fi
    [ -z "$why_app" ] || run_sim_half app
    [ -z "$why_package" ] || run_sim_half package
}

case "$mode" in
    changed) run_changed "$@" ;;
    host) [ $# -gt 0 ] || limited "$REPO_ROOT/scripts/test-scripts.sh"; run_host "$@" ;;
    sim) run_sim "$@" ;;
    all) limited "$REPO_ROOT/scripts/test-scripts.sh"; run_host; run_sim ;;
    *) echo "usage: scripts/test.sh [all|host|sim] [filter], or scripts/test.sh changed [base]" >&2; exit 2 ;;
esac
