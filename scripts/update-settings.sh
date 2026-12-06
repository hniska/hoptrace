# shellcheck shell=bash
# Shared by scripts/make-update.sh and scripts/publish-update.sh. Source this file; do not run it.
# The caller sets ENV_FILE first (update.local.env, or UPDATE_SETTINGS_FILE).
# The file is read as text. It is never run as shell code.

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# file_value NAME: the value of NAME in the settings file (last one wins).
file_value() {
    local name="$1" line key val result=""
    [ -f "$ENV_FILE" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="$(trim "$line")"
        case "$line" in ''|'#'*) continue ;; esac
        case "$line" in
            export[[:space:]]*) line="$(trim "${line#export}")" ;;
        esac
        case "$line" in *=*) ;; *) continue ;; esac
        key="$(trim "${line%%=*}")"
        [ "$key" = "$name" ] || continue
        val="$(trim "${line#*=}")"
        case "$val" in
            \"*\") val="${val#\"}"; val="${val%\"}" ;;
            \'*\') val="${val#\'}"; val="${val%\'}" ;;
            *[[:space:]]\#*)
                # The parser keeps all text after "=". A comment after a value
                # would become a part of the value, so stop here.
                echo "error: $name in $ENV_FILE has a '#' after a space. Comments must be on their own line." >&2
                return 1 ;;
        esac
        result="$(trim "$val")"
    done < "$ENV_FILE"
    printf '%s' "$result"
}

# setting NAME: the environment wins; the file is the fallback.
setting() {
    local name="$1" val
    val="$(trim "${!name:-}")"
    if [ -z "$val" ]; then val="$(file_value "$name")" || return 1; fi
    printf '%s' "$val"
}

# url_form_problem URL: print one short reason when URL has a wrong form, else
# nothing. Rule: https, or http to localhost or 127.0.0.1 (for tests). No space,
# quote or backslash. Same rule as the shared package, so the error shows
# before the slow build and not after it.
url_form_problem() {
    local url="$1" rest host
    case "$url" in
        *[[:space:]\"\'\\]*) echo "it has a space, quote or backslash"; return 0 ;;
        https://*) return 0 ;;
        http://*)
            rest="${url#http://}"; host="${rest%%[/?#:]*}"
            case "$host" in
                localhost|127.0.0.1) return 0 ;;
            esac
            echo "it uses http. Use https. Only localhost and 127.0.0.1 may use http"; return 0 ;;
    esac
    echo "it must start with https://"
}

# pinned_updates_version ROOT: the exactVersion of mac-app-updates in project.yml.
pinned_updates_version() {
    awk '/^[[:space:]]+mac-app-updates:/ { f = 1; next }
         f && /^[[:space:]]+exactVersion:/ { gsub(/["'"'"'[:space:]]/, "", $2); print $2; exit }
         f && /^[^[:space:]]/ { exit }' "$1/project.yml" 2>/dev/null
}

# find_updates_dir ROOT: the mac-app-updates package (its scripts). Order:
# MAC_APP_UPDATES_DIR (no version check), then the checkout that Xcode makes in
# build/dd. That checkout must have the version that project.yml pins. Else it
# is "not found", and build-app.sh resolves the packages again. Never a copy in
# this repo.
find_updates_dir() {
    local root="$1" cand tag want ok=false
    if [ -n "${MAC_APP_UPDATES_DIR:-}" ] && [ -x "$MAC_APP_UPDATES_DIR/scripts/make-appcast.sh" ]; then
        (cd "$MAC_APP_UPDATES_DIR" && pwd)
        return 0
    fi
    cand="$root/build/dd/SourcePackages/checkouts/mac-app-updates"
    [ -x "$cand/scripts/make-appcast.sh" ] || return 1
    want="$(pinned_updates_version "$root")"
    [ -n "$want" ] || return 1
    # The checkout must be at a tag with the pinned version (a "v" prefix is allowed).
    for tag in $(git -C "$cand" tag --points-at HEAD 2>/dev/null); do
        if [ "${tag#v}" = "${want#v}" ]; then ok=true; fi
    done
    [ "$ok" = true ] || return 1
    (cd "$cand" && pwd)
}

# need_updates_dir ROOT: like find_updates_dir, but stops with a clear message.
need_updates_dir() {
    local dir
    dir="$(find_updates_dir "$1" || true)"
    if [ -z "$dir" ]; then
        echo "error: Cannot find the mac-app-updates package with the version that project.yml pins ($(pinned_updates_version "$1")). Run scripts/build-app.sh first, or set MAC_APP_UPDATES_DIR." >&2
        return 1
    fi
    printf '%s' "$dir"
}
