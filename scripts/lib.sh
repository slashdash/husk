# Shared helpers for the shell integration scripts.
# Source after `cd "$(dirname "$0")/.."` with `set -eu` active.

resolve_bin() {
    BIN="${1:-target/husk}"
    if [ ! -x "$BIN" ]; then BIN="./husk"; fi
    if [ ! -x "$BIN" ]; then
        echo "build husk first (scripts/build-static.sh or blood build husk.main -o husk)" >&2
        exit 2
    fi
    BIN=$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")
}

resolve_install_bin() {
    BIN="${1:-target/husk}"
    case "$BIN" in
        /*) ;;
        *) BIN="$PWD/$BIN" ;;
    esac
    if [ ! -x "$BIN" ]; then
        echo "not executable: $BIN (build husk first)" >&2
        exit 2
    fi
    BIN=$(readlink -f "$BIN")
}

_find_cc_lookup() {
    if [ -n "${CC:-}" ] && command -v "$CC" >/dev/null 2>&1; then printf '%s\n' "$CC"; return 0; fi
    if [ -n "${BLOOD_CC:-}" ] && [ -x "$BLOOD_CC" ]; then printf '%s\n' "$BLOOD_CC"; return 0; fi
    if command -v clang >/dev/null 2>&1; then command -v clang; return 0; fi
    for candidate in "$1/.local/bin/blood-clang" "$1/.local/llvm/bin/clang"; do
        if [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
    done
    return 1
}

find_cc() {
    _find_cc_lookup "${HOME:-}"
}

find_cc_sudo() {
    user_home="${HOME:-}"
    if [ -n "${SUDO_USER:-}" ]; then
        sudo_home=$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6) || true
        if [ -n "$sudo_home" ]; then user_home="$sudo_home"; fi
    fi
    _find_cc_lookup "$user_home"
}

compile_fixture() {
    "$CC" -O2 -static "tests/fixtures/$1.c" -o "$2"
}

wait_until() {
    _tries="$1"; _interval="$2"; shift 2
    while [ "$_tries" -gt 0 ]; do
        if "$@" >/dev/null 2>&1; then return 0; fi
        _tries=$((_tries - 1)); sleep "$_interval"
    done
    return 1
}
