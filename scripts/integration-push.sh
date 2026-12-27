#!/bin/sh
# Exercise bounded chunked push and ranged blob confirmation against a local fake registry.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
resolve_bin "$@"
if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP: python3 not installed" >&2
    exit 77
fi
step="setup"
mkdir -p target
work=$(mktemp -d "$PWD/target/husk-push.XXXXXX")
rpid=""
cleanup() {
    status=$?
    if [ -n "$rpid" ]; then kill "$rpid" 2>/dev/null || true; wait "$rpid" 2>/dev/null || true; fi
    if [ "$status" -ne 0 ]; then echo "FAIL: push integration exited $status during: $step" >&2; fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/ctx" "$work/registry"
python3 - "$work/ctx/blob.bin" <<'PY'
import sys
with open(sys.argv[1], 'wb') as f:
    f.write((b'husk-push-payload-' * 300000)[:5 * 1024 * 1024 + 123])
PY
printf 'FROM scratch\nCOPY blob.bin /blob.bin\n' > "$work/ctx/Dockerfile"
export BPACK_STORE="$work/store" HUSK_HOME="$work/home"
step="build"
"$BIN" build -t pushdemo:local "$work/ctx" >/dev/null 2>&1 || { echo "FAIL: image build failed" >&2; exit 1; }
step="start fake registry"
python3 tests/fixtures/fake_registry.py "$work/registry" "$work/port" >"$work/registry.log" 2>&1 &
rpid=$!
i=0
while [ ! -s "$work/port" ] && [ "$i" -lt 100 ]; do i=$((i+1)); sleep 0.05; done
[ -s "$work/port" ] || { echo "FAIL: fake registry did not start" >&2; cat "$work/registry.log" >&2; exit 1; }
port=$(cat "$work/port")
step="push"
digest=$("$BIN" push pushdemo:local "http://127.0.0.1:$port/test/pushdemo:v1" 2>"$work/push.err") || {
    echo "FAIL: push failed" >&2; cat "$work/push.err" >&2; exit 1
}
printf '%s\n' "$digest" | grep -q '^sha256:[0-9a-f]\{64\}$' || { echo "FAIL: bad push digest: $digest" >&2; exit 1; }
[ -s "$work/registry/test_pushdemo/manifests/v1" ] || { echo "FAIL: manifest not stored" >&2; exit 1; }
# The 5 MiB layer must be stored intact (chunked PATCH path), and the config blob too.
count=$(find "$work/registry/test_pushdemo/blobs" -type f | wc -l)
[ "$count" -eq 2 ] || { echo "FAIL: expected 2 stored blobs, got $count" >&2; find "$work/registry" -type f >&2; exit 1; }
step="push again (all blobs already present)"
"$BIN" push pushdemo:local "http://127.0.0.1:$port/test/pushdemo:v1" >/dev/null 2>"$work/push2.err" || { echo "FAIL: repeat push failed" >&2; cat "$work/push2.err" >&2; exit 1; }
step="pull with ranged blob streaming"
out=$(BPACK_STORE="$work/store2" "$BIN" pull "http://127.0.0.1:$port/test/pushdemo:v1" 2>"$work/pull.err") || { echo "FAIL: pull failed" >&2; cat "$work/pull.err" >&2; exit 1; }
[ "$out" = "127.0.0.1:$port/test/pushdemo:v1" ] || { echo "FAIL: pull output: $out" >&2; exit 1; }
index="$work/store2/127.0.0.1:$port/test/pushdemo:v1/index.json"
[ -f "$index" ] || { echo "FAIL: pulled image layout missing" >&2; exit 1; }
blobs=$(find "$work/store2/127.0.0.1:$port/test/pushdemo:v1/blobs/sha256" -type f | wc -l)
[ "$blobs" -eq 3 ] || { echo "FAIL: expected 3 pulled blobs (config+layer+manifest), got $blobs" >&2; find "$work/store2" -type f >&2; exit 1; }
echo "ok: husk push integration passed"
