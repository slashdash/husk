#!/bin/sh
# Install and enable the husk Docker API daemon as a systemd user service.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
resolve_install_bin "$@"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$UNIT_DIR"
sed "s|@BIN@|$BIN|g" config/systemd/husk.service.in > "$UNIT_DIR/husk.service"
cp config/systemd/husk.socket "$UNIT_DIR/husk.socket"
if [ "${HUSK_SKIP_SYSTEMCTL:-0}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload
    systemctl --user enable --now husk.socket
fi
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
echo "installed systemd user units in $UNIT_DIR"
echo "DOCKER_HOST=unix://$RUNTIME_DIR/husk.sock"
