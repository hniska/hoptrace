#!/bin/bash
# Upload the update made by scripts/make-update.sh, then publish it.
# The shared script in mac-app-updates does the work: it uploads the zip with
# your upload command, checks the uploaded zip, writes the signed appcast.xml
# with the full zip address, uploads appcast.xml and checks the live feed.
# This script builds nothing and asks nothing.
#
# Usage: scripts/publish-update.sh [--zip FILE] [--out DIR] [--keep N]
#   --zip FILE   the zip to publish (default: <app name>.zip in the --out folder)
#   --out DIR    folder of make-update.sh (default build/update)
#   --keep N     pass to the shared script (how many old versions stay in the feed)
#
# Settings (the environment wins over update.local.env in the repo root):
#   UPDATE_UPLOAD_COMMAND   program that uploads one file. It gets the file as its one
#                           argument. The last line of its output is the download URL.
#                           A leading "~" is the home folder.
#   UPDATE_FEED_URL         https URL of appcast.xml
#   UPDATE_KEY_ACCOUNT      Keychain account of the signing key
#   UPDATE_ED_KEY_FILE      or: file with the private key
# Give one of UPDATE_KEY_ACCOUNT and UPDATE_ED_KEY_FILE.
# UPDATE_SETTINGS_FILE names another settings file (used by the tests).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${UPDATE_SETTINGS_FILE:-$ROOT/update.local.env}"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "error: $*" >&2; exit 1; }

OUT="$ROOT/build/update"
ZIP=""
KEEP=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --zip) [ $# -ge 2 ] || { echo "error: --zip needs a value" >&2; exit 2; }; ZIP="$2"; shift 2 ;;
        --out) [ $# -ge 2 ] || { echo "error: --out needs a value" >&2; exit 2; }; OUT="$2"; shift 2 ;;
        --keep) [ $# -ge 2 ] || { echo "error: --keep needs a value" >&2; exit 2; }; KEEP="$2"; shift 2 ;;
        *) echo "error: unknown argument: $1" >&2; exit 2 ;;
    esac
done

# shellcheck source=update-settings.sh
. "$ROOT/scripts/update-settings.sh"

UPLOAD_COMMAND="$(setting UPDATE_UPLOAD_COMMAND)"
FEED_URL="$(setting UPDATE_FEED_URL)"
ACCOUNT="$(setting UPDATE_KEY_ACCOUNT)"
KEY_FILE="$(setting UPDATE_ED_KEY_FILE)"

MISSING=()
[ -n "$UPLOAD_COMMAND" ] || MISSING+=("UPDATE_UPLOAD_COMMAND (program that uploads a file)")
[ -n "$FEED_URL" ] || MISSING+=("UPDATE_FEED_URL (https URL of appcast.xml)")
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
problem="$(url_form_problem "$FEED_URL")"
[ -z "$problem" ] || die "UPDATE_FEED_URL is not valid: $problem ($FEED_URL)"

# A literal "~" at the start means the home folder (the value is not run by a shell).
# shellcheck disable=SC2088
case "$UPLOAD_COMMAND" in
    "~") UPLOAD_COMMAND="$HOME" ;;
    "~/"*) UPLOAD_COMMAND="$HOME/${UPLOAD_COMMAND#"~/"}" ;;
esac
[ -f "$UPLOAD_COMMAND" ] && [ -x "$UPLOAD_COMMAND" ] \
    || die "UPDATE_UPLOAD_COMMAND is not an executable file: $UPLOAD_COMMAND"

[ -n "$ZIP" ] || ZIP="$OUT/${HOPTRACE_APP_NAME:-HopTrace}.zip"
[ -f "$ZIP" ] || die "Zip not found: $ZIP. Run scripts/make-update.sh first, or give --zip."

UPDATES_DIR="$(need_updates_dir "$ROOT")" || exit 1
[ -x "$UPDATES_DIR/scripts/publish-update.sh" ] \
    || die "Cannot find scripts/publish-update.sh in the mac-app-updates package: $UPDATES_DIR"

ARGS=(--zip "$ZIP" --out "$OUT" --upload-command "$UPLOAD_COMMAND" --feed-url "$FEED_URL"
      --build-dir "$ROOT/build/dd/SourcePackages")
if [ -n "$ACCOUNT" ]; then ARGS+=(--account "$ACCOUNT"); else ARGS+=(--ed-key-file "$KEY_FILE"); fi
if [ -n "$KEEP" ]; then ARGS+=(--keep "$KEEP"); fi

exec "$UPDATES_DIR/scripts/publish-update.sh" "${ARGS[@]}"
