#!/bin/sh
# Exercise in-Blood nftables netlink mutation in a fresh user+network namespace.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
resolve_bin "$@"
if ! "$BIN" network nft-selftest; then
    echo "FAIL: nftables netlink selftest" >&2
    exit 1
fi
echo "ok: husk nftables selftest passed"
