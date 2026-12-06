#!/bin/bash
# Tests of the update build (scripts/build-app.sh, scripts/make-update.sh).
#
# Runs offline after the packages are resolved once. It uses ad-hoc signing
# (SIGN_IDENTITY=-), a throw-away key file, a test bundle ID and a test app
# name. It never reads the login Keychain and never reads update.local.env
# (UPDATE_SETTINGS_FILE points to a file that does not exist).
# The app and the zips go to a temporary folder. The builds use build/dd.
#
# Usage: scripts/test-update-build.sh [--fast]
#   --fast   only the checks that need no build (about 1 second)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAST=false
case "${1:-}" in
    --fast) FAST=true ;;
    "") ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
esac

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hoptrace-update-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
check() { # check NAME COMMAND...
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi
}
check_not() {
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then bad "$name"; else ok "$name"; fi
}
contains() { grep -q -- "$2" "$1"; }

# A clean environment: no real settings can reach these tests.
unset UPDATE_FEED_URL UPDATE_PUBLIC_ED_KEY UPDATE_DOWNLOAD_URL_PREFIX UPDATE_UPLOAD_COMMAND \
      UPDATE_KEY_ACCOUNT UPDATE_ED_KEY_FILE BUILD_NUMBER NOTARY_PROFILE
export UPDATE_SETTINGS_FILE="$WORK/no-such-settings.env"
export SIGN_IDENTITY=-
export HOPTRACE_BUNDLE_ID=se.niska.hoptrace.buildtest
export HOPTRACE_APP_NAME=HopTraceBuildTest
export HOPTRACE_OUT_DIR="$WORK/out"

# --- Rules that need no build --------------------------------------------------

# shellcheck source=build-number.sh
. "$ROOT/scripts/build-number.sh"
for n in 1 7 1001 20260101; do
    check "build number $n is valid" test -z "$(build_number_problem "$n")"
done
for n in "" 0 007 -1 1.5 abc "1 2" 12a; do
    check "build number '$n' is refused" test -n "$(build_number_problem "$n")"
done
check "BUILD_NUMBER wins over the history" \
    test "$(BUILD_NUMBER=4242 planned_build_number "$ROOT")" = 4242
HIST="$(planned_build_number "$ROOT")"
check "history count is a positive number ($HIST)" test -z "$(build_number_problem "$HIST")"
check "no history gives no number" test -z "$(planned_build_number "$WORK")"

# shellcheck source=update-settings.sh
ENV_FILE="$WORK/settings.env"
. "$ROOT/scripts/update-settings.sh"
cat > "$ENV_FILE" <<'EOF'
# comment
UPDATE_FEED_URL=https://example.org/old.xml
export UPDATE_FEED_URL="https://example.org/appcast.xml"
UPDATE_KEY_ACCOUNT='hoptrace-test'
EOF
check "settings file: last value wins, quotes and export removed" \
    test "$(file_value UPDATE_FEED_URL)" = "https://example.org/appcast.xml"
check "settings file: single quotes removed" test "$(file_value UPDATE_KEY_ACCOUNT)" = hoptrace-test
check "environment wins over the file" \
    test "$(UPDATE_FEED_URL=https://example.org/env.xml setting UPDATE_FEED_URL)" = https://example.org/env.xml
echo 'UPDATE_ED_KEY_FILE=/x/key # my key' >> "$ENV_FILE"
check_not "an inline comment is an error" file_value UPDATE_ED_KEY_FILE
check "https URL is valid" test -z "$(url_form_problem https://example.org/a.xml)"
check "http to 127.0.0.1 is valid" test -z "$(url_form_problem http://127.0.0.1:8765/a.xml)"
check "http to another host is refused" test -n "$(url_form_problem http://example.org/a.xml)"
check "ftp is refused" test -n "$(url_form_problem ftp://example.org/a.xml)"

# Build number: jj and git must agree for the same revision (finding: the
# working-copy change must not count).
if command -v jj >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
    REPO="$WORK/repo"
    mkdir -p "$REPO"
    (cd "$REPO" && jj git init --colocate >/dev/null 2>&1 \
        && jj config set --repo user.name Test >/dev/null 2>&1 \
        && jj config set --repo user.email test@example.org >/dev/null 2>&1 \
        && echo a > a && jj commit -m one >/dev/null 2>&1 \
        && echo b > b && jj commit -m two >/dev/null 2>&1 \
        && echo c > c)
    check "jj and git give the same build number" \
        test "$(planned_build_number "$REPO")" = "$(git -C "$REPO" rev-list --count HEAD)"
    check "the build number is 2 for 2 commits" test "$(planned_build_number "$REPO")" = 2
else
    echo "note: jj or git not found; the jj build number test is skipped"
fi

# shellcheck disable=SC2016
# find_updates_dir: the checkout must have the pinned version (project.yml).
FAKE="$WORK/fakeroot"
CO="$FAKE/build/dd/SourcePackages/checkouts/mac-app-updates"
mkdir -p "$CO/scripts"
printf '#!/bin/sh\n' > "$CO/scripts/make-appcast.sh"; chmod +x "$CO/scripts/make-appcast.sh"
printf 'packages:\n  mac-app-updates:\n    url: https://example.org/x\n    exactVersion: 1.2.3\n' > "$FAKE/project.yml"
(cd "$CO" && git init -q && git -c user.name=t -c user.email=t@example.org commit -q --allow-empty -m x && git tag 1.2.2)
check_not "an old checkout is not accepted" env -u MAC_APP_UPDATES_DIR bash -c '. "$1"; find_updates_dir "$2"' _ "$ROOT/scripts/update-settings.sh" "$FAKE"
(cd "$CO" && git tag 1.2.3)
check "a checkout with the pinned version is accepted" env -u MAC_APP_UPDATES_DIR bash -c '. "$1"; find_updates_dir "$2"' _ "$ROOT/scripts/update-settings.sh" "$FAKE"
(cd "$CO" && git tag -d 1.2.3 >/dev/null && git tag -d 1.2.2 >/dev/null && git tag 9.9.9)
check "MAC_APP_UPDATES_DIR skips the version check" env MAC_APP_UPDATES_DIR="$CO" bash -c '. "$1"; find_updates_dir "$2"' _ "$ROOT/scripts/update-settings.sh" "$FAKE"
check_not "a wrong version is not accepted" env -u MAC_APP_UPDATES_DIR bash -c '. "$1"; find_updates_dir "$2"' _ "$ROOT/scripts/update-settings.sh" "$FAKE"

# shellcheck disable=SC2016
# --help must print the usage and not code.
for s in build-app make-update publish-update test-update-build; do
    check_not "--help of $s.sh prints no code" bash -c '"$1" --help | grep -q "^set -e"' _ "$ROOT/scripts/$s.sh"
    check "--help of $s.sh prints Usage" bash -c '"$1" --help | grep -q "^Usage:"' _ "$ROOT/scripts/$s.sh"
done

# --- Checks that stop before the build ----------------------------------------

# (d) A bad BUILD_NUMBER fails before the build.
OUT="$WORK/d.log"
if BUILD_NUMBER=12a "$ROOT/scripts/build-app.sh" >"$OUT" 2>&1; then
    bad "(d) bad BUILD_NUMBER: the build must fail"
else
    ok "(d) bad BUILD_NUMBER: the build fails"
fi
check "(d) the error names BUILD_NUMBER" contains "$OUT" "BUILD_NUMBER must be a positive whole number"
check_not "(d) xcodebuild did not run" contains "$OUT" "Building"
check "(d) no app was made" test ! -e "$HOPTRACE_OUT_DIR/$HOPTRACE_APP_NAME.app"

# A test bundle ID can never be notarized.
OUT="$WORK/n.log"
check_not "--notarize with a test bundle ID fails" "$ROOT/scripts/build-app.sh" --notarize
"$ROOT/scripts/build-app.sh" --notarize >"$OUT" 2>&1 || true
check "--notarize error names the test bundle ID" contains "$OUT" "test builds only"

# The signing identity. A fake "security" shows a Developer ID in the Keychain.
FAKEBIN="$WORK/fakebin"
mkdir -p "$FAKEBIN"
printf '#!/bin/sh\necho '"'"'  1) ABCDEF "Developer ID Application: Test Co (TEAM1234)"'"'"'\n' > "$FAKEBIN/security"
chmod +x "$FAKEBIN/security"
sign_decision() { # sign_decision ARGS... : the identity line of build-app.sh --check-only
    env -u SIGN_IDENTITY PATH="$FAKEBIN:$PATH" "$ROOT/scripts/build-app.sh" --check-only "$@" 2>&1 | grep '^Signing identity:' || true
}
check "plain build with a Developer ID in the Keychain: ad-hoc" \
    test "$(sign_decision)" = "Signing identity: - (ad-hoc)"
check "--require-updates picks the Developer ID" \
    contains <(sign_decision --require-updates) "Developer ID Application: Test Co"
check "SIGN_IDENTITY wins over the Keychain" \
    test "$(SIGN_IDENTITY=Mine env PATH="$FAKEBIN:$PATH" "$ROOT/scripts/build-app.sh" --check-only 2>&1 | grep '^Signing identity:')" = "Signing identity: Mine"
OUT="$WORK/id.log"
HOPTRACE_APP_NAME=Other HOPTRACE_BUNDLE_ID=se.niska.hoptrace "$ROOT/scripts/build-app.sh" --check-only >"$OUT" 2>&1 && bad "release bundle ID with a test app name must fail"
if [ -s "$OUT" ] && ! grep -q 'unknown argument' "$OUT"; then ok "release bundle ID with a test app name fails"; else bad "release bundle ID with a test app name fails"; fi
check "the error names the real database" contains "$OUT" "release bundle ID"

# A failed build must not leave an old zip for publish-update.sh.
mkdir -p "$HOPTRACE_OUT_DIR"
echo old > "$HOPTRACE_OUT_DIR/$HOPTRACE_APP_NAME.zip"
UPDATE_FEED_URL=https://example.org/appcast.xml UPDATE_PUBLIC_ED_KEY=AAAA \
    UPDATE_DOWNLOAD_URL_PREFIX=https://example.org UPDATE_KEY_ACCOUNT=test-account \
    "$ROOT/scripts/make-update.sh" --no-feed-check --notarize --out "$WORK/mu" >"$WORK/mu.log" 2>&1 \
    && bad "make-update with a failing build must fail"
check "make-update with a failing build fails" grep -q "test builds only" "$WORK/mu.log"
check "make-update removed the old zip before the build" test ! -e "$HOPTRACE_OUT_DIR/$HOPTRACE_APP_NAME.zip"

# publish-update.sh looks for the zip with the app name.
printf '#!/bin/sh\n' > "$WORK/up.sh"; chmod +x "$WORK/up.sh"
mkdir -p "$WORK/pub"
UPDATE_UPLOAD_COMMAND="$WORK/up.sh" UPDATE_FEED_URL=https://example.org/appcast.xml UPDATE_KEY_ACCOUNT=test-account \
    "$ROOT/scripts/publish-update.sh" --out "$WORK/pub" >"$WORK/pu.log" 2>&1 || true
check "publish-update default zip has the app name" contains "$WORK/pu.log" "$WORK/pub/$HOPTRACE_APP_NAME.zip"

if [ "$FAST" = true ]; then
    echo ""
    echo "passed: $PASS, failed: $FAIL (fast mode: no build)"
    [ "$FAIL" -eq 0 ]
    exit
fi

# --- A throw-away signing key (no Keychain) -----------------------------------

UPDATES_DIR="$(find_updates_dir "$ROOT" || true)"
if [ -z "$UPDATES_DIR" ]; then
    echo "Resolving the packages (needs the network one time)..."
    (cd "$ROOT" && xcodegen generate --quiet && \
        xcodebuild -project HopTrace.xcodeproj -scheme HopTrace -derivedDataPath build/dd \
        -resolvePackageDependencies -quiet)
    UPDATES_DIR="$(find_updates_dir "$ROOT")"
fi
KEY="$WORK/test.key"
head -c 32 /dev/urandom | base64 > "$KEY"
PUB="$(python3 -I "$UPDATES_DIR/scripts/lib/ed25519_public_key.py" "$KEY")"
SIGN_UPDATE="$("$UPDATES_DIR/scripts/sparkle-tools.sh" --build-dir "$ROOT/build/dd/SourcePackages")/sign_update"

# (c) One setting alone fails (before the build).
OUT="$WORK/c.log"
if UPDATE_FEED_URL=http://127.0.0.1:8765/appcast.xml BUILD_NUMBER=999 \
    "$ROOT/scripts/build-app.sh" >"$OUT" 2>&1; then
    bad "(c) feed URL with no key: the build must fail"
else
    ok "(c) feed URL with no key: the build fails"
fi
check "(c) the error names the missing key" contains "$OUT" "UPDATE_PUBLIC_ED_KEY is missing"
check_not "(c) xcodebuild did not run" contains "$OUT" "Building"
if UPDATE_PUBLIC_ED_KEY="$PUB" BUILD_NUMBER=999 "$ROOT/scripts/build-app.sh" >"$OUT" 2>&1; then
    bad "(c) key with no feed URL: the build must fail"
else
    ok "(c) key with no feed URL: the build fails"
fi
check "(c) the error names the missing feed URL" contains "$OUT" "UPDATE_FEED_URL is missing"
check_not "(c) --require-updates with no settings fails" "$ROOT/scripts/build-app.sh" --require-updates

plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }
APP="$HOPTRACE_OUT_DIR/$HOPTRACE_APP_NAME.app"

# (a) No settings: no update keys, a valid signature.
OUT="$WORK/a.log"
if BUILD_NUMBER=1000 "$ROOT/scripts/build-app.sh" >"$OUT" 2>&1; then
    ok "(a) build with no settings"
else
    bad "(a) build with no settings"; tail -30 "$OUT"
fi
check "(a) app exists" test -d "$APP"
check_not "(a) no SUFeedURL" plist "$APP" SUFeedURL
check_not "(a) no SUPublicEDKey" plist "$APP" SUPublicEDKey
check "(a) test bundle ID" test "$(plist "$APP" CFBundleIdentifier)" = "$HOPTRACE_BUNDLE_ID"
check "(a) test app name" test "$(plist "$APP" CFBundleName)" = "$HOPTRACE_APP_NAME"
check "(a) build number 1000" test "$(plist "$APP" CFBundleVersion)" = 1000
check "(a) signature is valid" codesign --verify --deep --strict "$APP"
check "(a) log says OFF" contains "$OUT" "Update feature: OFF"
check "(a) zip exists" test -f "$HOPTRACE_OUT_DIR/$HOPTRACE_APP_NAME.zip"

# (b) With settings: six keys, Sparkle, a valid signature, zip and signed appcast.xml.
OUT="$WORK/b.log"
FEED_DIR="$WORK/feed"
if UPDATE_FEED_URL=http://127.0.0.1:8765/appcast.xml UPDATE_PUBLIC_ED_KEY="$PUB" \
    UPDATE_DOWNLOAD_URL_PREFIX=http://127.0.0.1:8765 UPDATE_ED_KEY_FILE="$KEY" BUILD_NUMBER=1001 \
    "$ROOT/scripts/make-update.sh" --no-feed-check --out "$FEED_DIR" >"$OUT" 2>&1; then
    ok "(b) make-update with settings"
else
    bad "(b) make-update with settings"; tail -30 "$OUT"
fi
check "(b) SUFeedURL" test "$(plist "$APP" SUFeedURL)" = http://127.0.0.1:8765/appcast.xml
check "(b) SUPublicEDKey" test "$(plist "$APP" SUPublicEDKey)" = "$PUB"
check "(b) SUEnableAutomaticChecks" test "$(plist "$APP" SUEnableAutomaticChecks)" = true
check "(b) SUAllowsAutomaticUpdates" test "$(plist "$APP" SUAllowsAutomaticUpdates)" = false
check "(b) SUVerifyUpdateBeforeExtraction" test "$(plist "$APP" SUVerifyUpdateBeforeExtraction)" = true
check "(b) SURequireSignedFeed" test "$(plist "$APP" SURequireSignedFeed)" = true
check "(b) build number 1001" test "$(plist "$APP" CFBundleVersion)" = 1001
check "(b) Sparkle framework" test -d "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app"
check "(b) no XPC services" test ! -e "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"
check "(b) Sparkle licence" test -f "$APP/Contents/Resources/Licenses/Sparkle-LICENSE.txt"
check "(b) signature is valid" codesign --verify --deep --strict "$APP"
check "(b) log says ON" contains "$OUT" "Update feature: ON (feed host: 127.0.0.1"
ZIP="$FEED_DIR/$HOPTRACE_APP_NAME-1001.zip"
check "(b) release zip" test -f "$ZIP"
check "(b) appcast.xml" test -f "$FEED_DIR/appcast.xml"
check "(b) appcast has the zip URL" contains "$FEED_DIR/appcast.xml" "http://127.0.0.1:8765/$HOPTRACE_APP_NAME-1001.zip"
check "(b) appcast signature is valid" "$SIGN_UPDATE" --verify --ed-key-file "$KEY" "$FEED_DIR/appcast.xml"
check "(b) zip signature is valid" "$SIGN_UPDATE" --verify --ed-key-file "$KEY" "$ZIP" \
    "$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$FEED_DIR/appcast.xml" | head -n 1)"
sed 's/1001/1002/' "$FEED_DIR/appcast.xml" > "$WORK/changed.xml"
check_not "(b) a changed appcast fails the check" "$SIGN_UPDATE" --verify --ed-key-file "$KEY" "$WORK/changed.xml"

echo ""
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
