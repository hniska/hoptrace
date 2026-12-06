# shellcheck shell=bash
# Shared by scripts/build-app.sh, scripts/make-update.sh and the tests.
# Source this file; do not run it.

# planned_build_number DIR: the build number that build-app.sh will write.
# A BUILD_NUMBER in the environment wins. Else the number of changes in the
# history (jj, then git). jj does not count the working-copy change, so it gives
# the same number as git for the same revision. After you squash or abandon
# changes, the number can go down: then set BUILD_NUMBER. Prints nothing when there is no history.
planned_build_number() {
    local dir="$1" n="${BUILD_NUMBER:-}"
    if [ -z "$n" ] && command -v jj >/dev/null 2>&1; then
        n="$(cd "$dir" && jj log --ignore-working-copy --no-graph -r '::@- ~ root()' -T '"x\n"' 2>/dev/null | wc -l | tr -d ' ')"
    fi
    if [ -z "$n" ] || [ "$n" = "0" ]; then
        n="$(git -C "$dir" rev-list --count HEAD 2>/dev/null || true)"
    fi
    if [ "$n" = "0" ]; then n=""; fi
    printf '%s' "$n"
}

# build_number_problem N: print one short reason when N is not a positive
# whole number, else nothing. Sparkle compares CFBundleVersion as a number.
build_number_problem() {
    case "$1" in
        '') echo "it is empty" ;;
        *[!0-9]*) echo "it has a character that is not a digit" ;;
        0*) echo "it must be higher than 0 and have no leading zero" ;;
    esac
}
