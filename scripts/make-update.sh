#!/bin/bash
# Build the app and make the files for an update. This script uploads nothing.
#   With UPDATE_DOWNLOAD_URL_PREFIX: the zip and a signed appcast.xml.
#   With only UPDATE_UPLOAD_COMMAND: the zip only. Then run scripts/publish-update.sh,
#   which uploads the zip, writes appcast.xml and uploads it.
#
# Usage: scripts/make-update.sh [--notarize] [--out DIR] [--no-feed-check] [--check-only]
#   --notarize        notarize the app (needs a Developer ID identity)
#   --out DIR         folder for the files (default build/update)
#   --no-feed-check   do not read the live feed (offline use). Then the build
#                     number is not compared with the number in the feed.
#   --check-only      run the checks that come before the build, then stop
#
# Settings (the environment wins over update.local.env in the repo root):
#   UPDATE_FEED_URL             https URL of appcast.xml
#   UPDATE_PUBLIC_ED_KEY        Sparkle public key (base64 of 32 bytes)
#   UPDATE_DOWNLOAD_URL_PREFIX  folder URL where the zip will be served
#   UPDATE_UPLOAD_COMMAND       or: program that uploads a file (for publish-update.sh)
#   UPDATE_KEY_ACCOUNT          Keychain account of the signing key
#   UPDATE_ED_KEY_FILE          or: file with the private key
# Give one of UPDATE_KEY_ACCOUNT and UPDATE_ED_KEY_FILE.
# Give UPDATE_DOWNLOAD_URL_PREFIX or UPDATE_UPLOAD_COMMAND. If you give both,
# this script uses the prefix and ignores the upload command.
# BUILD_NUMBER, SIGN_IDENTITY and the other settings of scripts/build-app.sh apply.
#
# UPDATE_SETTINGS_FILE names another settings file (used by the tests).
# The file is read as text. It is never run as shell code.
# Lines: KEY=value, optional "export ", optional quotes. "#" lines are comments.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${UPDATE_SETTINGS_FILE:-$ROOT/update.local.env}"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "error: $*" >&2; exit 1; }

NOTARIZE=false
OUT="$ROOT/build/update"
FEED_CHECK=true
CHECK_ONLY=false
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --notarize) NOTARIZE=true; shift ;;
        --no-feed-check) FEED_CHECK=false; shift ;;
        --check-only) CHECK_ONLY=true; shift ;;
        --out) [ $# -ge 2 ] || { echo "error: --out needs a value" >&2; exit 2; }; OUT="$2"; shift 2 ;;
        *) echo "error: unknown argument: $1" >&2; exit 2 ;;
    esac
done

# shellcheck source=update-settings.sh
. "$ROOT/scripts/update-settings.sh"
# shellcheck source=build-number.sh
. "$ROOT/scripts/build-number.sh"

FEED_URL="$(setting UPDATE_FEED_URL)"
PUBLIC_KEY="$(setting UPDATE_PUBLIC_ED_KEY)"
PREFIX="$(setting UPDATE_DOWNLOAD_URL_PREFIX)"
UPLOAD_COMMAND="$(setting UPDATE_UPLOAD_COMMAND)"
ACCOUNT="$(setting UPDATE_KEY_ACCOUNT)"
KEY_FILE="$(setting UPDATE_ED_KEY_FILE)"

# Check the settings before the build, which is slow.
MISSING=()
[ -n "$FEED_URL" ] || MISSING+=("UPDATE_FEED_URL (https URL of appcast.xml)")
[ -n "$PUBLIC_KEY" ] || MISSING+=("UPDATE_PUBLIC_ED_KEY (Sparkle public key)")
if [ -z "$PREFIX" ] && [ -z "$UPLOAD_COMMAND" ]; then
    MISSING+=("UPDATE_DOWNLOAD_URL_PREFIX (folder URL where the zip is served) or UPDATE_UPLOAD_COMMAND (program that uploads a file)")
fi
if [ -z "$ACCOUNT" ] && [ -z "$KEY_FILE" ]; then
    MISSING+=("UPDATE_KEY_ACCOUNT or UPDATE_ED_KEY_FILE (the signing key)")
fi
if [ ${#MISSING[@]} -gt 0 ]; then
    echo "error: these settings are missing:" >&2
    printf '  - %s\n' "${MISSING[@]}" >&2
    echo "Set them in the environment or in $ENV_FILE" >&2
    exit 1
fi
if [ -n "$ACCOUNT" ] && [ -n "$KEY_FILE" ]; then
    die "Set UPDATE_KEY_ACCOUNT or UPDATE_ED_KEY_FILE, not both."
fi
[ -z "$KEY_FILE" ] || [ -f "$KEY_FILE" ] || die "UPDATE_ED_KEY_FILE not found: $KEY_FILE"

if [ -n "$PREFIX" ] && [ -n "$UPLOAD_COMMAND" ]; then
    echo "note: UPDATE_DOWNLOAD_URL_PREFIX and UPDATE_UPLOAD_COMMAND are both set. This script uses the prefix and ignores the upload command."
fi

for pair in "UPDATE_FEED_URL|$FEED_URL" "UPDATE_DOWNLOAD_URL_PREFIX|$PREFIX"; do
    name="${pair%%|*}"; value="${pair#*|}"
    [ -n "$value" ] || continue
    problem="$(url_form_problem "$value")"
    [ -z "$problem" ] || die "$name is not valid: $problem ($value)"
done

if [ -n "${BUILD_NUMBER:-}" ]; then
    problem="$(build_number_problem "$BUILD_NUMBER")"
    [ -z "$problem" ] || die "BUILD_NUMBER must be a positive whole number ($problem): $BUILD_NUMBER"
fi

# In a new clone the package is fetched by the build, so it can be missing here.
UPDATES_DIR="$(find_updates_dir "$ROOT" || true)"

# Check 1: the signing key must fit UPDATE_PUBLIC_ED_KEY. make-appcast.sh checks
# this too, but after the build. For UPDATE_KEY_ACCOUNT there is no check here:
# reading a Keychain key can ask the user for a password.
if [ -n "$KEY_FILE" ]; then
    KEYSCRIPT="$UPDATES_DIR/scripts/lib/ed25519_public_key.py"
    if [ -n "$UPDATES_DIR" ] && [ -f "$KEYSCRIPT" ]; then
        DERIVED="$(python3 -I "$KEYSCRIPT" "$KEY_FILE")" \
            || die "Cannot read UPDATE_ED_KEY_FILE. It must hold base64 of a 32-byte seed."
        [ "$DERIVED" = "$PUBLIC_KEY" ] \
            || die "The public key of UPDATE_ED_KEY_FILE ($DERIVED) does not match UPDATE_PUBLIC_ED_KEY ($PUBLIC_KEY). The app would refuse the updates."
    else
        echo "note: the shared package is not here yet, so the signing key is not checked before the build. The check after the build still runs."
    fi
fi

# Check 2: the build number must be higher than the highest one in the live feed.
if [ "$FEED_CHECK" = true ]; then
    PLANNED="$(planned_build_number "$ROOT")"
    if [ -z "$PLANNED" ]; then
        echo "note: the build number is not known before the build, so it is not compared with the feed. The check after the build still runs."
    else
        FEED_FILE="$(mktemp)"
        CODE="$(curl -sSL --max-time 30 -o "$FEED_FILE" -w '%{http_code}' "$FEED_URL" 2>/dev/null)" || CODE="000"
        case "$CODE" in
            404) rm -f "$FEED_FILE"; echo "note: the feed returned 404. This is the first release." ;;
            200)
                MAX=0
                for v in $(grep -Eo 'sparkle:version(>|=")[0-9]+' "$FEED_FILE" | sed 's/.*[>"]//'); do
                    if [ "$v" -gt "$MAX" ]; then MAX="$v"; fi
                done
                rm -f "$FEED_FILE"
                [ "$PLANNED" -gt "$MAX" ] \
                    || die "Build $PLANNED is not higher than build $MAX in the feed. Set a higher BUILD_NUMBER."
                echo "Feed check: build $PLANNED is higher than $MAX in the feed." ;;
            *) rm -f "$FEED_FILE"; die "Could not read the feed (HTTP $CODE): $FEED_URL" ;;
        esac
    fi
fi

if [ "$CHECK_ONLY" = true ]; then
    echo "The checks before the build passed."
    exit 0
fi

# Build. Remove an old zip first: a failed build must not leave a zip that
# publish-update.sh could upload. The settings go to build-app.sh through the environment.
rm -f "${HOPTRACE_OUT_DIR:-$ROOT/build}/${HOPTRACE_APP_NAME:-HopTrace}.zip"
BUILD_ARGS=(--require-updates)
if [ "$NOTARIZE" = true ]; then BUILD_ARGS+=(--notarize); fi
UPDATE_FEED_URL="$FEED_URL" UPDATE_PUBLIC_ED_KEY="$PUBLIC_KEY" \
    "$ROOT/scripts/build-app.sh" "${BUILD_ARGS[@]}"

APP_NAME="${HOPTRACE_APP_NAME:-HopTrace}"
ZIP="${HOPTRACE_OUT_DIR:-$ROOT/build}/$APP_NAME.zip"
[ -f "$ZIP" ] || die "The build did not make $ZIP"
# The build fetches the shared package in a new clone, so look again.
[ -n "$UPDATES_DIR" ] || UPDATES_DIR="$(need_updates_dir "$ROOT")" || exit 1

mkdir -p "$OUT"
if [ -z "$PREFIX" ]; then
    # Upload-command flow: no appcast yet. The zip address is known only after the upload.
    cp -f "$ZIP" "$OUT/$APP_NAME.zip"
    echo ""
    echo "Zip: $OUT/$APP_NAME.zip"
    echo "No appcast.xml made: the zip address comes from the upload."
    echo "Next step: scripts/publish-update.sh"
    exit 0
fi

APPCAST_ARGS=(--zip "$ZIP" --out "$OUT" --download-url-prefix "$PREFIX" --build-dir "$ROOT/build/dd/SourcePackages")
if [ -n "$ACCOUNT" ]; then
    APPCAST_ARGS+=(--account "$ACCOUNT")
else
    APPCAST_ARGS+=(--ed-key-file "$KEY_FILE")
fi
if [ "$FEED_CHECK" = true ]; then APPCAST_ARGS+=(--feed-url "$FEED_URL"); fi

echo ""
"$UPDATES_DIR/scripts/make-appcast.sh" "${APPCAST_ARGS[@]}"
