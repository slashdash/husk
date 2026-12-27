#!/bin/sh
# Native CLI smoke for pause/unpause, stats/top, logs prune, rename, and save/load.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
resolve_bin "$@"
CC=$(find_cc) || { echo "no clang found: set CC or BLOOD_CC" >&2; exit 2; }
step="setup"
mkdir -p target
work=$(mktemp -d "$PWD/target/husk-native.XXXXXX")
cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then echo "FAIL: native integration exited $status during: $step" >&2; fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/ctx"
compile_fixture hello "$work/ctx/hello"
printf 'FROM scratch\nCOPY hello /hello\n' > "$work/ctx/Dockerfile"
export BPACK_STORE="$work/store" HUSK_HOME="$work/home"
step="build"
"$BIN" build -t native:local "$work/ctx" >/dev/null 2>&1 || { echo "FAIL: build" >&2; exit 1; }

step="run"
"$BIN" run -d --name np native:local /hello sleep >/dev/null || { echo "FAIL: run -d" >&2; exit 1; }
wait_until 200 0.02 grep -q '"status":"running"' "$work/home/containers/np/state.json" || true

step="pause/unpause"
"$BIN" pause np >/dev/null || { echo "FAIL: pause" >&2; exit 1; }
grep -q '"paused":true' "$work/home/containers/np/state.json" || { echo "FAIL: paused state" >&2; exit 1; }
"$BIN" unpause np >/dev/null || { echo "FAIL: unpause" >&2; exit 1; }
grep -q '"paused":false' "$work/home/containers/np/state.json" || { echo "FAIL: unpaused state" >&2; exit 1; }

step="stats"
"$BIN" stats np | grep -q '^np	' || { echo "FAIL: stats output" >&2; exit 1; }

step="top"
"$BIN" top np | grep -q '/hello sleep' || { echo "FAIL: top output" >&2; exit 1; }

step="stop and rename"
"$BIN" stop np >/dev/null || { echo "FAIL: stop" >&2; exit 1; }
"$BIN" rename np np2 >/dev/null || { echo "FAIL: rename" >&2; exit 1; }
"$BIN" ps | grep -q '^np2	' || { echo "FAIL: renamed ps" >&2; exit 1; }
if "$BIN" rename np2 np >/dev/null 2>&1; then
    # np2 -> np is valid (old name free); rename back so the next check exercises rejection.
    "$BIN" rename np np2 >/dev/null
fi

step="stream logs and events"
log="$work/home/containers/np2/output.log"
dd if=/dev/zero of="$log" bs=65537 count=3 2>/dev/null
printf 'end\n' >> "$log"
"$BIN" logs np2 > "$work/log-copy"
cmp "$log" "$work/log-copy"
mv "$log" "$log.keep"
ln -s "$log.keep" "$log"
if "$BIN" logs np2 > "$work/symlink-copy" 2>/dev/null || [ -s "$work/symlink-copy" ]; then
    echo "FAIL: logs accepted a symlink" >&2; exit 1
fi
rm "$log"
mv "$log.keep" "$log"
mkdir "$work/history"
python3 - "$work/history" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
# The first byte of a two-byte UTF-8 character ends the first read.
prefix = b'{"Type":"container","Action":"start","pad":"'
line = prefix + b"x" * (65535 - len(prefix)) + 'é"}\n'.encode()
last = b'{"Type":"container","Action":"stop"}\n'
(root / "events.jsonl").write_bytes(line + b"x" * (8 * 1024 * 1024 + 1) + b"\n" + last + b'{"unfinished":')
(root / "expected").write_bytes(line + last)
PY
HUSK_HOME="$work/history" "$BIN" events --filter type=container > "$work/history/out"
cmp "$work/history/expected" "$work/history/out"

step="logs prune"
printf 'unrelated\n' > "$log.keep"
printf 'rotated\n' > "$work/home/containers/np2/output.log.1"
"$BIN" logs prune --dry-run | grep -q 'output.log.1' || { echo "FAIL: prune dry-run" >&2; exit 1; }
[ -f "$work/home/containers/np2/output.log.1" ] || { echo "FAIL: dry-run removed log" >&2; exit 1; }
"$BIN" logs prune | grep -q 'output.log.1' || { echo "FAIL: prune output" >&2; exit 1; }
[ ! -f "$work/home/containers/np2/output.log.1" ] || { echo "FAIL: prune kept rotated log" >&2; exit 1; }
[ -f "$log.keep" ] || { echo "FAIL: prune removed unnumbered file" >&2; exit 1; }

step="save/load"
"$BIN" save -o "$work/img.tar" native:local || { echo "FAIL: save" >&2; exit 1; }
out=$(BPACK_STORE="$work/store2" "$BIN" load -i "$work/img.tar") || { echo "FAIL: load -i" >&2; exit 1; }
[ "$out" = "native:local" ] || { echo "FAIL: load output: $out" >&2; exit 1; }
out=$(BPACK_STORE="$work/store3" "$BIN" load < "$work/img.tar") || { echo "FAIL: load stdin" >&2; exit 1; }
[ "$out" = "native:local" ] || { echo "FAIL: load stdin output: $out" >&2; exit 1; }
step="cp, diff, commit, export, import"
"$BIN" run -d --name fc native:local /hello sleep >/dev/null || { echo "FAIL: run fc" >&2; exit 1; }
wait_until 200 0.02 grep -q '"status":"running"' "$work/home/containers/fc/state.json" || true
"$BIN" exec fc /hello write /native.txt native-data >/dev/null || { echo "FAIL: exec write" >&2; exit 1; }
"$BIN" cp fc:/native.txt "$work/copied.txt" || { echo "FAIL: cp out" >&2; exit 1; }
[ "$(cat "$work/copied.txt")" = "native-data" ] || { echo "FAIL: cp out content" >&2; exit 1; }
printf 'host-data' > "$work/host.txt"
"$BIN" cp "$work/host.txt" fc:/host.txt || { echo "FAIL: cp in" >&2; exit 1; }
[ "$("$BIN" exec fc /hello read /host.txt)" = "host-data" ] || { echo "FAIL: cp in content" >&2; exit 1; }
"$BIN" diff fc | grep -q 'A /native.txt' || { echo "FAIL: diff output" >&2; exit 1; }
"$BIN" export -o "$work/export.tar" fc || { echo "FAIL: export" >&2; exit 1; }
tar -tf "$work/export.tar" | grep -q 'native.txt' || { echo "FAIL: export content" >&2; exit 1; }
"$BIN" stop fc >/dev/null || { echo "FAIL: stop fc" >&2; exit 1; }
"$BIN" commit fc nativecommit:local >/dev/null || { echo "FAIL: commit" >&2; exit 1; }
[ "$("$BIN" run --rm nativecommit:local /hello read /native.txt)" = "native-data" ] || { echo "FAIL: committed image content" >&2; exit 1; }
mkdir -p "$work/imp"
cp "$work/ctx/hello" "$work/imp/hello"
printf 'import-data' > "$work/imp/data.txt"
tar -C "$work/imp" -cf "$work/imp.tar" .
"$BIN" import -c 'CMD ["/hello","read","/data.txt"]' "$work/imp.tar" nativeimport:local >/dev/null || { echo "FAIL: import" >&2; exit 1; }
[ "$("$BIN" run --rm nativeimport:local)" = "import-data" ] || { echo "FAIL: imported image content" >&2; exit 1; }
"$BIN" rm fc >/dev/null || { echo "FAIL: rm fc" >&2; exit 1; }
"$BIN" rm np2 >/dev/null || { echo "FAIL: rm np2" >&2; exit 1; }

step="login/logout"
auth="$work/auth.json"
out=$(REGISTRY_AUTH_FILE="$auth" "$BIN" login -u alice -p secret 127.0.0.1:5000) || { echo "FAIL: login" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'Login Succeeded' || { echo "FAIL: login output: $out" >&2; exit 1; }
grep -q '127.0.0.1:5000' "$auth" && grep -q '"auth"' "$auth" || { echo "FAIL: auth file missing login" >&2; cat "$auth" >&2; exit 1; }
REGISTRY_AUTH_FILE="$auth" "$BIN" logout 127.0.0.1:5000 >/dev/null || { echo "FAIL: logout" >&2; exit 1; }
if grep -q '127.0.0.1:5000' "$auth"; then echo "FAIL: logout left credentials" >&2; cat "$auth" >&2; exit 1; fi
echo "ok: husk native integration passed"
