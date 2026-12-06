#!/bin/bash
# Build HopTrace.app (Release) into build/, sign it and zip it.
#
# Usage: scripts/build-app.sh [--require-updates] [--notarize] [--check-only]
#   --require-updates  fail when the update settings are missing (release builds)
#   --notarize         notarize and staple the app (needs a Developer ID identity
#                      and a notarytool profile, see NOTARY_PROFILE)
#   --check-only       run the checks that come before the build, print the signing
#                      identity, then stop
#
# Update feature (Sparkle): set UPDATE_FEED_URL and UPDATE_PUBLIC_ED_KEY in the
# environment or in update.local.env (repo root, not in version control).
# Set both or none. With none, the build has no update feature.
#
# Other settings (environment):
#   BUILD_NUMBER          CFBundleVersion. Default: the number of changes in the history
#                         (without the working-copy change). After you squash or abandon
#                         changes, set BUILD_NUMBER, so the number does not go down.
#   SIGN_IDENTITY         codesign identity. "-" means ad-hoc. Default: ad-hoc for a
#                         plain build (it works offline). With --notarize or
#                         --require-updates: the first "Developer ID Application"
#                         identity in the Keychain, else ad-hoc.
#   NOTARY_PROFILE        notarytool keychain profile. Default: HopTrace-notary
#   UPDATE_SETTINGS_FILE  another settings file in place of update.local.env (tests)
#   MAC_APP_UPDATES_DIR   another mac-app-updates folder (default: the checkout in build/dd)
#   HOPTRACE_BUNDLE_ID    tests only: another bundle ID. Cannot be notarized.
#   HOPTRACE_APP_NAME     tests only: another app and process name. Cannot be notarized.
#   HOPTRACE_OUT_DIR      folder for the app and the zip. Default: build/
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "error: $*" >&2; exit 1; }

NOTARIZE=false
REQUIRE_UPDATES=false
CHECK_ONLY=false
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --notarize) NOTARIZE=true; shift ;;
        --require-updates) REQUIRE_UPDATES=true; shift ;;
        --check-only) CHECK_ONLY=true; shift ;;
        *) echo "error: unknown argument: $1" >&2; exit 2 ;;
    esac
done

# shellcheck source=build-number.sh
. "$ROOT/scripts/build-number.sh"
# shellcheck source=update-settings.sh
ENV_FILE="${UPDATE_SETTINGS_FILE:-$ROOT/update.local.env}"
. "$ROOT/scripts/update-settings.sh"

RELEASE_BUNDLE_ID=se.niska.hoptrace
RELEASE_APP_NAME=HopTrace
BUNDLE_ID="${HOPTRACE_BUNDLE_ID:-$RELEASE_BUNDLE_ID}"
APP_NAME="${HOPTRACE_APP_NAME:-$RELEASE_APP_NAME}"
OUT_DIR="${HOPTRACE_OUT_DIR:-$ROOT/build}"
DD="$ROOT/build/dd"

# --- Checks before the slow build ---------------------------------------------

case "$BUNDLE_ID" in
    *[!A-Za-z0-9.-]*|'') die "HOPTRACE_BUNDLE_ID may have only letters, digits, '.' and '-'." ;;
esac
case "$APP_NAME" in
    *[!A-Za-z0-9]*|'') die "HOPTRACE_APP_NAME may have only letters and digits." ;;
esac
IS_TEST=false
if [ "$BUNDLE_ID" != "$RELEASE_BUNDLE_ID" ] || [ "$APP_NAME" != "$RELEASE_APP_NAME" ]; then IS_TEST=true; fi
# A copy with another name but the release bundle ID would open the real database.
if [ "$APP_NAME" != "$RELEASE_APP_NAME" ] && [ "$BUNDLE_ID" = "$RELEASE_BUNDLE_ID" ]; then
    die "HOPTRACE_APP_NAME is not $RELEASE_APP_NAME, but HOPTRACE_BUNDLE_ID is the release bundle ID. This copy would open the real database. Set HOPTRACE_BUNDLE_ID too."
fi

# BUILD_NUMBER must be a positive whole number.
if [ -n "${BUILD_NUMBER:-}" ]; then
    PROBLEM="$(build_number_problem "$BUILD_NUMBER")"
    [ -z "$PROBLEM" ] || die "BUILD_NUMBER must be a positive whole number ($PROBLEM): $BUILD_NUMBER"
fi

# The signing identity. A plain build is ad-hoc: a Developer ID signature has a
# secure timestamp, which needs the network. A release build (--notarize or
# --require-updates) takes the first Developer ID identity in the Keychain.
if [ -n "${SIGN_IDENTITY:-}" ]; then
    SIGN_ID="$SIGN_IDENTITY"
elif [ "$NOTARIZE" = true ] || [ "$REQUIRE_UPDATES" = true ]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep -m1 "Developer ID Application" | sed -E 's/.*"(.+)"$/\1/' || true)"
    [ -n "$SIGN_ID" ] || SIGN_ID="-"
else
    SIGN_ID="-"
fi
if [ "$SIGN_ID" = "-" ]; then echo "Signing identity: - (ad-hoc)"; else echo "Signing identity: $SIGN_ID"; fi

if [ "$NOTARIZE" = true ]; then
    # A test build must never reach notarization or a shared zip.
    [ "$IS_TEST" = false ] || die "HOPTRACE_BUNDLE_ID and HOPTRACE_APP_NAME are for test builds only. Do not use them with --notarize."
    [ "$SIGN_ID" != "-" ] || die "Cannot notarize an ad-hoc build. Install a Developer ID Application identity, or set SIGN_IDENTITY."
fi

if [ "$CHECK_ONLY" = true ]; then
    echo "The checks before the build passed."
    exit 0
fi

XCODEGEN=(xcodegen)
if ! command -v xcodegen >/dev/null 2>&1; then
    command -v mise >/dev/null 2>&1 || die "xcodegen not found. Run: mise install"
    XCODEGEN=(mise exec -- xcodegen)
fi
echo "Generating the Xcode project..."
"${XCODEGEN[@]}" generate --quiet

# The update scripts come from the checkout of the pinned package version.
# In a new clone, resolve the packages first (this needs the network).
UPDATES_DIR="$(find_updates_dir "$ROOT" || true)"
if [ -z "$UPDATES_DIR" ]; then
    echo "Resolving the Swift packages..."
    xcodebuild -project HopTrace.xcodeproj -scheme HopTrace -derivedDataPath "$DD" \
        -resolvePackageDependencies -quiet
    UPDATES_DIR="$(find_updates_dir "$ROOT" || true)"
fi
[ -n "$UPDATES_DIR" ] || die "Cannot find the mac-app-updates package. Set MAC_APP_UPDATES_DIR."
UPDATE_SCRIPTS="$UPDATES_DIR/scripts"

WRITE_ARGS=(--env-file "$ENV_FILE")
if [ "$REQUIRE_UPDATES" = true ]; then WRITE_ARGS+=(--require); fi

# Check the update settings on a scratch Info.plist, so a bad setting stops the
# build now and not after it. The real write comes after the build.
CHECK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/hoptrace-build.XXXXXX")"
trap 'rm -rf "$CHECK_DIR"' EXIT
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
    '<plist version="1.0"><dict/></plist>' > "$CHECK_DIR/Info.plist"
"$UPDATE_SCRIPTS/write-update-keys.sh" "$CHECK_DIR/Info.plist" "${WRITE_ARGS[@]}" >/dev/null 2>"$CHECK_DIR/err" \
    || { cat "$CHECK_DIR/err" >&2; exit 1; }

# --- Build ----------------------------------------------------------------------

XCB=(xcodebuild -project HopTrace.xcodeproj -scheme HopTrace -configuration Release
     -derivedDataPath "$DD" -quiet)
if [ "$IS_TEST" = true ]; then
    XCB+=("HOPTRACE_BUNDLE_ID=$BUNDLE_ID" "HOPTRACE_APP_NAME=$APP_NAME")
    echo "Test build: bundle ID $BUNDLE_ID, app name $APP_NAME"
fi
echo "Building $APP_NAME.app (Release)..."
"${XCB[@]}" build

PRODUCT="$DD/Build/Products/Release/$APP_NAME.app"
[ -d "$PRODUCT" ] || die "The build did not make $PRODUCT"
mkdir -p "$OUT_DIR"
APP="$OUT_DIR/$APP_NAME.app"
PLIST="$APP/Contents/Info.plist"
rm -rf "$APP"
ditto "$PRODUCT" "$APP"

# The build number goes into the bundle before the app is signed.
NUMBER="$(planned_build_number "$ROOT")"
if [ -n "$NUMBER" ]; then
    PROBLEM="$(build_number_problem "$NUMBER")"
    [ -z "$PROBLEM" ] || die "The build number is not valid ($PROBLEM): $NUMBER"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NUMBER" "$PLIST"
fi
echo "Build number: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"

# Update settings (feed URL and public key). None: nothing is written and the
# build has no update feature.
"$UPDATE_SCRIPTS/write-update-keys.sh" "$PLIST" "${WRITE_ARGS[@]}"

# Sparkle is MIT-licensed. Ship its licence text.
SPARKLE_LICENSE=""
for cand in "$DD/SourcePackages/artifacts/sparkle/Sparkle/LICENSE" \
            "$DD/SourcePackages/checkouts/Sparkle/LICENSE"; do
    if [ -f "$cand" ]; then SPARKLE_LICENSE="$cand"; break; fi
done
if [ -n "$SPARKLE_LICENSE" ]; then
    mkdir -p "$APP/Contents/Resources/Licenses"
    cp "$SPARKLE_LICENSE" "$APP/Contents/Resources/Licenses/Sparkle-LICENSE.txt"
else
    echo "warning: Sparkle LICENSE not found; the licence text is not in the app." >&2
fi

# Xcode embeds Sparkle.framework with its XPC services. embed-sparkle.sh puts in
# a clean copy with no XPC services (the app has no sandbox) and signs it inside
# out. Then the outer app is signed, with no --deep.
FRAMEWORK="$("$UPDATE_SCRIPTS/sparkle-tools.sh" --build-dir "$DD/SourcePackages" --framework)"
"$UPDATE_SCRIPTS/embed-sparkle.sh" "$APP" --framework "$FRAMEWORK" --identity "$SIGN_ID"

if [ "$SIGN_ID" != "-" ]; then
    echo "Signing with: $SIGN_ID"
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
else
    # No hardened runtime for an ad-hoc signature: library validation would
    # refuse the ad-hoc Sparkle framework, and the app would not start.
    echo "Ad-hoc signature, no hardened runtime (local use only)."
    codesign --force --sign - "$APP"
fi

VERIFY_STATUS=0
VERIFY_OUT="$(codesign --verify --deep --strict --verbose=2 "$APP" 2>&1)" || VERIFY_STATUS=$?
printf '%s\n' "$VERIFY_OUT" | tail -2
[ "$VERIFY_STATUS" -eq 0 ] || die "The code signature does not verify."

ZIP="$OUT_DIR/$APP_NAME.zip"
rm -f "$ZIP"
if [ "$NOTARIZE" = true ]; then
    PROFILE="${NOTARY_PROFILE:-HopTrace-notary}"
    echo "Notarizing (notarytool profile: $PROFILE)..."
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
    xcrun stapler staple "$APP"
    rm -f "$ZIP"
fi
ditto -c -k --keepParent "$APP" "$ZIP"

echo ""
echo "Built:  $APP"
echo "Zipped: $ZIP"
FEED_URL="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$PLIST" 2>/dev/null || true)"
if [ -n "$FEED_URL" ]; then
    FEED_HOST="${FEED_URL#*://}"; FEED_HOST="${FEED_HOST%%/*}"
    echo "Update feature: ON (feed host: $FEED_HOST)"
else
    echo "Update feature: OFF (no UPDATE_FEED_URL / UPDATE_PUBLIC_ED_KEY)"
fi
if [ "$NOTARIZE" != true ]; then
    echo "(not notarized)"
fi
