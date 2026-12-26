# Shared by build.sh and test.sh. Source it; do not run it.
#
# - Uses the full Xcode even when xcode-select points at the command line tools.
# - Never asks the keychain for credentials while resolving packages: a keychain
#   prompt blocks an unattended build forever. Every dependency is public.

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED_DATA="${AVANEVIS_DERIVED_DATA:-$REPO_ROOT/build/DerivedData}"
SIMULATOR="${AVANEVIS_SIMULATOR:-iPhone 18 Pro Max}"
PACKAGE_DIR="$REPO_ROOT/Packages/AvaNevisKit"

xcode() {
    # Ad-hoc signing embeds the App Group entitlement in simulator binaries
    # (CODE_SIGNING_ALLOWED=NO drops it) without a team, account or keychain prompt.
    xcodebuild "$@" -quiet \
        -project "$REPO_ROOT/AvaNevis.xcodeproj" \
        -scheme AvaNevis \
        -derivedDataPath "$DERIVED_DATA" \
        -packageAuthorizationProvider netrc \
        -skipPackageUpdates \
        CODE_SIGN_IDENTITY="-" \
        CODE_SIGNING_REQUIRED=NO \
        DEVELOPMENT_TEAM=""
}
