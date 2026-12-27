#!/bin/sh
# Install a narrow AppArmor profile that lets the given husk binary create
# unprivileged user namespaces on Ubuntu 24.04+ (where
# kernel.apparmor_restrict_unprivileged_userns=1 is set).
set -eu
cd "$(dirname "$0")/.."

. scripts/lib.sh
resolve_install_bin "$@"

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
sed "s|@HUSK_PATH@|$BIN|g" config/apparmor/husk > "$tmp"

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    SUDO=sudo
fi
$SUDO install -m 0644 "$tmp" /etc/apparmor.d/husk
PARSER=$(command -v apparmor_parser || true)
if [ -z "$PARSER" ]; then
    for candidate in /usr/sbin/apparmor_parser /sbin/apparmor_parser; do
        if [ -x "$candidate" ]; then PARSER="$candidate"; break; fi
    done
fi
if [ -z "$PARSER" ]; then
    echo "apparmor_parser not found" >&2
    exit 2
fi
$SUDO "$PARSER" -r /etc/apparmor.d/husk
echo "installed AppArmor userns profile for $BIN"
