# Shared by the other scripts here. Source it; do not run it.
#
# - Uses the full Xcode even when xcode-select points at the command line tools.
# - Stops a build or test run that hangs (AVANEVIS_TIME_LIMIT, in seconds).
# - Builds no editor index: only Xcode uses it, and Xcode makes its own.
# - Never asks the keychain for credentials while resolving packages: a keychain
#   prompt blocks an unattended build forever. Every dependency is public.
# - Drops what a git hook sets (GIT_DIR, GIT_INDEX_FILE and so on): git, also the
#   one that Xcode and SwiftPM start, must look at the folder it is called for.

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

unset $(git rev-parse --local-env-vars)

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED_DATA="${AVANEVIS_DERIVED_DATA:-$REPO_ROOT/build/DerivedData}"
SIMULATOR="${AVANEVIS_SIMULATOR:-iPhone 18 Pro Max}"
PACKAGE_DIR="$REPO_ROOT/Packages/AvaNevisKit"
# Far above a first build in an empty folder. For each command, not for a script.
TIME_LIMIT="${AVANEVIS_TIME_LIMIT:-1800}"

limited() {
    python3 "$REPO_ROOT/scripts/with-limit.py" "$TIME_LIMIT" "$@"
}

# llama.cpp and TinyASR are not in Git. Every build and every package test needs them.
# The small repositories of test-scripts.sh have no such scripts.
need_libraries() {
    for library in llama tinyasr; do
        [ ! -f "$REPO_ROOT/scripts/$library.sh" ] || sh "$REPO_ROOT/scripts/$library.sh" || return
    done
}

xcode() {
    need_libraries || return
    # Ad-hoc signing embeds the App Group entitlement in simulator binaries
    # (CODE_SIGNING_ALLOWED=NO drops it) without a team, account or keychain prompt.
    limited xcodebuild "$@" -quiet \
        -project "$REPO_ROOT/AvaNevis.xcodeproj" \
        -scheme AvaNevis \
        -derivedDataPath "$DERIVED_DATA" \
        -packageAuthorizationProvider netrc \
        -skipPackageUpdates \
        CODE_SIGN_IDENTITY="-" \
        CODE_SIGNING_REQUIRED=NO \
        DEVELOPMENT_TEAM="" \
        COMPILER_INDEX_STORE_ENABLE=NO
}
