#!/usr/bin/env bash
#
# prism-build.sh -- keep the native Prism plugin matching the installed Hyprland.
#
# The plugin is compiled against one Hyprland and its libraries. An update changes
# them and the old build is refused (issue #24). This rebuilds it when that happened.
#
#   prism-build.sh         rebuild if stale        (waybar/scripts/run-update.sh)
#   prism-build.sh load    the same, then load it  (hypr/config/prism_native.lua)
#
# Does nothing unless opted in. PRISM_NATIVE_FLAG and PRISM_NATIVE_SO override the
# paths, as they do for the Lua driver.

set -uo pipefail

flag=${PRISM_NATIVE_FLAG:-$HOME/.config/hypr/prism-native}
so=${PRISM_NATIVE_SO:-$HOME/.config/hypr/plugins/prism/build/prism.so}
[[ -e "$flag" ]] || exit 0

src="$(dirname "$(readlink -f "$0")")/../../plugins/prism"
run="${XDG_RUNTIME_DIR:-/tmp}/prism"
result="$run/load-result"
log="${XDG_CACHE_HOME:-$HOME/.cache}/prism-build.log"

say() {
    echo "Prism: $*"
    notify-send -a Prism Prism "$*" 2>/dev/null
    return 0
}

installed_abi() { Hyprland --version-json 2>/dev/null | jq -r '.abiHash // empty'; }

# Prints why a build is needed; fails when it is not.
stale_reason() {
    local built want
    [[ -f "$so" ]] || { echo "not built yet"; return 0; }
    # Not "ldd | grep -q": grep leaves early and pipefail would report a failure.
    if grep -q 'not found' <<<"$(ldd "$so" 2>/dev/null)"; then
        echo "a library it needs is gone"
        return 0
    fi
    want=$(installed_abi)
    built=$(readelf -p .prism_abi "$so" 2>/dev/null |
        sed -nE 's/^[[:blank:]]*\[[[:blank:]]*0\][[:blank:]]*([^[:blank:]]+)[[:blank:]]*$/\1/p')
    [[ -n "$want" && "$built" != "$want" ]] || return 1
    echo "Hyprland or a library was updated"
}

build() {
    local why
    mkdir -p "$run" "${log%/*}"
    # One build at a time; a second caller waits and then finds nothing to do.
    exec 9>"$run/build.lock"
    flock 9
    why=$(stale_reason) || return 0
    say "rebuilding: $why"
    # -B: a package's headers keep the time the package was built, which can be
    # older than our objects, and plain make would then skip them.
    if ! nice -n 19 make -B -j1 -C "$src" BUILD_DIR="$(dirname "$so")" >"$log" 2>&1; then
        echo "the rebuild failed, see $log" >"$result"
        say "rebuild FAILED, the old overview is used. See $log"
        return 1
    fi
    say "rebuilt"
}

loaded() { grep -q 'Plugin Prism' <<<"$(hyprctl plugin list 2>/dev/null)"; }

load() {
    local running installed
    build || return 1
    loaded && return 0
    installed=$(installed_abi)
    running=$(hyprctl version -j 2>/dev/null | jq -r '.abiHash // empty')
    # After an update the old compositor keeps running until the next login.
    if [[ -n "$running" && -n "$installed" && "$running" != "$installed" ]]; then
        echo "Hyprland was updated; log out and in" >"$result"
        say "ready after you log out and in"
        return 1
    fi
    for _ in 1 2 3; do
        hyprctl plugin load "$so" >"$result" 2>&1
        loaded && return 0
        sleep 1.5
    done
    say "did not load: $(cat "$result")"
    return 1
}

case "${1:-}" in
    "") build ;;
    load) load ;;
    *) echo "usage: $0 [load]" >&2; exit 2 ;;
esac
