#!/bin/sh
# Integration smoke test for husk. Needs a Linux host where the current
# user can create user, mount, PID, UTS, IPC and network namespaces, or root.
# Exits 77 when the host blocks namespaces (e.g. AppArmor's
# kernel.apparmor_restrict_unprivileged_userns=1).
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
resolve_bin "$@"

CC=$(find_cc_sudo) || { echo "no clang found: set CC or BLOOD_CC" >&2; exit 2; }

# Keep the work tree on the project filesystem (often ext4), not /tmp, so the
# overlayfs rootfs test exercises the real overlay path rather than the fallback.
mkdir -p target
work=$(mktemp -d "$PWD/target/husk-it.XXXXXX")
step="setup"
trap 'status=$?; if [ "$status" -ne 0 ] && [ "$status" -ne 77 ]; then echo "FAIL: integration exited $status during: $step" >&2; if [ -d "${HUSK_HOME:-}/containers" ]; then for d in "$HUSK_HOME"/containers/*; do [ -d "$d" ] || continue; echo "--- container $(basename "$d")" >&2; for f in state.json config.json output.log; do if [ -f "$d/$f" ]; then echo "[$f]" >&2; cat "$d/$f" >&2; echo >&2; fi; done; done; fi; echo "work retained for inspection: $work" >&2; else rm -rf "$work"; fi' EXIT
mkdir -p "$work/ctx"
compile_fixture hello "$work/ctx/hello"
compile_fixture netserver "$work/ctx/netserver"
printf 'FROM scratch\nCOPY hello /hello\nCOPY netserver /netserver\n' > "$work/ctx/Dockerfile"
export BPACK_STORE="$work/store"
export HUSK_HOME="$work/home"

step="build image"
echo "== $step"
"$BIN" build -t husk-it:local "$work/ctx" >/dev/null 2>&1
"$BIN" images | grep -qx 'docker.io/library/husk-it:local'

# 1. Foreground run: PID 1 is init, workload is PID 2 with ppid 1.
step="foreground run"
echo "== $step"
set +e
out=$("$BIN" run --hostname testbox -e HUSK_TEST=ok -w /tmp husk-it:local -- /hello 2>"$work/err")
status=$?
set -e
if [ "$status" -ne 0 ]; then
    if grep -q 'Operation not permitted\|errno 1' "$work/err"; then
        echo "SKIP: namespaces are blocked on this host:" >&2
        cat "$work/err" >&2
        exit 77
    fi
    echo "FAIL: run exited $status" >&2
    cat "$work/err" >&2
    printf '%s\n' "$out" >&2
    exit 1
fi
expected='hello pid=2 ppid=1 uid=0 gid=0 host=testbox cwd=/tmp msg=ok osrelease=0 marker=-'
if [ "$out" != "$expected" ]; then
    echo "FAIL: expected: $expected" >&2
    echo "      got:      $out" >&2
    exit 1
fi

# 2. Exit status propagation and ephemeral cleanup.
step="exit status + ephemeral cleanup"
echo "== $step"
set +e
"$BIN" run husk-it:local -- /hello 7 >/dev/null
code=$?
set -e
if [ "$code" -ne 7 ]; then
    echo "FAIL: exit status 7 was not propagated (got $code)" >&2
    exit 1
fi
if [ -n "$(ls -A "$HUSK_HOME/containers" 2>/dev/null || true)" ]; then
    echo "FAIL: ephemeral container directory was not cleaned up" >&2
    exit 1
fi

wait_state() {
    if wait_until 200 0.05 grep -q "\"status\":\"$1\"" "$HUSK_HOME/containers/$2/state.json"; then return 0; fi
    echo "FAIL: container $2 did not reach status $1" >&2
    cat "$HUSK_HOME/containers/$2/state.json" >&2 || true
    return 1
}

# 3. Overlay rootfs: the image is in the shared lower cache and writes persist
step="overlay rootfs + detached run"
echo "== $step"
step="overlay: run -d svc"
"$BIN" run -d --name svc -e HUSK_WRITE=1 husk-it:local -- /hello >/dev/null || { echo "FAIL: run -d svc failed" >&2; exit 1; }
step="overlay: wait svc exited"
wait_state exited svc
step="overlay: layout check"
grep -q '"layout":"overlay"' "$HUSK_HOME/containers/svc/config.json" || { echo "FAIL: layout is not overlay" >&2; exit 1; }
step="overlay: upper marker file"
test -f "$HUSK_HOME/containers/svc/upper/marker" || { echo "FAIL: upper/marker missing" >&2; exit 1; }
step="overlay: upper marker content"
test "$(cat "$HUSK_HOME/containers/svc/upper/marker")" = "persisted" || { echo "FAIL: upper/marker content mismatch" >&2; exit 1; }
step="overlay: logs marker"
"$BIN" logs svc | grep -q 'marker=persisted' || { echo "FAIL: logs svc missing marker=persisted" >&2; "$BIN" logs svc >&2 || true; exit 1; }
step="overlay: lower cache"
test -n "$(find "$BPACK_STORE/.cache/roots" -mindepth 1 -maxdepth 1 -type d | head -n 1)" || { echo "FAIL: no cached lower root" >&2; exit 1; }
step="overlay: inspect status"
"$BIN" inspect svc | grep -q '"status":"exited"' || { echo "FAIL: inspect status not exited" >&2; exit 1; }
step="overlay: attach output"
"$BIN" attach svc | grep -q 'marker=persisted' || { echo "FAIL: attach output missing marker" >&2; exit 1; }

# 4. Detached lifecycle: ps, logs, stop (signal forwarding to workload), rm.
step="lifecycle: run -d / ps / logs / stop / rm"
echo "== $step"
step="lifecycle: run -d sleeper"
"$BIN" run -d --name sleeper husk-it:local -- /hello sleep >/dev/null || { echo "FAIL: run -d sleeper failed" >&2; exit 1; }
step="lifecycle: wait running"
wait_state running sleeper
step="lifecycle: ps running"
"$BIN" ps | grep -q 'sleeper[[:space:]]*running' || { echo "FAIL: ps does not show sleeper running" >&2; "$BIN" ps >&2; exit 1; }
step="lifecycle: logs sleeper"
ready=0
tries=100
while [ "$tries" -gt 0 ]; do
    if "$BIN" logs sleeper 2>/dev/null | grep -q 'sleeper ready'; then ready=1; break; fi
    tries=$((tries - 1))
    sleep 0.05
done
if [ "$ready" -ne 1 ]; then
    echo "FAIL: logs sleeper missing ready line" >&2
    "$BIN" logs sleeper >&2 || true
    exit 1
fi
step="lifecycle: exec into running container"
set +e
exec_out=$("$BIN" exec sleeper -- /hello 7 2>"$work/exec_err")
exec_code=$?
set -e
if [ "$exec_code" -ne 7 ]; then
    echo "FAIL: exec exit status 7 not propagated (got $exec_code)" >&2
    cat "$work/exec_err" >&2 || true
    exit 1
fi
case "$exec_out" in
    *"uid=0 gid=0 host=husk"*) ;;
    *) echo "FAIL: exec output mismatch: $exec_out" >&2; exit 1 ;;
esac
step="lifecycle: stop sleeper"
"$BIN" stop sleeper >/dev/null || { echo "FAIL: stop sleeper failed" >&2; exit 1; }
step="lifecycle: wait exited"
wait_state exited sleeper
step="lifecycle: exit code 143"
grep -q '"exit_code":143' "$HUSK_HOME/containers/sleeper/state.json" || { echo "FAIL: stop exit code is not 143" >&2; exit 1; }
step="lifecycle: ps exited"
"$BIN" ps | grep -q 'sleeper[[:space:]]*exited' || { echo "FAIL: ps does not show sleeper exited" >&2; exit 1; }
step="lifecycle: rm"
"$BIN" rm sleeper >/dev/null || { echo "FAIL: rm sleeper failed" >&2; exit 1; }
"$BIN" rm svc >/dev/null || { echo "FAIL: rm svc failed" >&2; exit 1; }
if [ -d "$HUSK_HOME/containers/sleeper" ] || [ -d "$HUSK_HOME/containers/svc" ]; then
    echo "FAIL: rm did not remove container directories" >&2
    exit 1
fi

# 5. create + start + logs.
step="create + start + logs"
echo "== $step"
step="create"
name=$("$BIN" create --name created husk-it:local -- /hello) || { echo "FAIL: create failed" >&2; exit 1; }
test "$name" = "created" || { echo "FAIL: create printed '$name'" >&2; exit 1; }
step="create: ps created"
"$BIN" ps | grep -q 'created[[:space:]]*created' || { echo "FAIL: ps does not show created container" >&2; "$BIN" ps >&2; exit 1; }
step="create: start"
"$BIN" start created >/dev/null || { echo "FAIL: start created failed" >&2; exit 1; }
step="create: wait exited"
wait_state exited created
step="create: logs"
"$BIN" logs created | grep -q 'hello pid=2 ppid=1' || { echo "FAIL: logs created mismatch" >&2; "$BIN" logs created >&2 || true; exit 1; }
step="create: rm"
"$BIN" rm created >/dev/null || { echo "FAIL: rm created failed" >&2; exit 1; }

# 6. --keep preserves an unnamed container directory for inspection.
step="--keep"
echo "== $step"
"$BIN" run --keep --hostname kept husk-it:local -- /hello >/dev/null 2>"$work/keep_err"
kept=$(sed -n 's/^container directory: //p' "$work/keep_err")
test -n "$kept" && test -f "$kept/config.json"
"$BIN" rm "$(basename "$kept")" >/dev/null

step="hardening: caps + seccomp + read-only + tmpfs"
sec_out=$("$BIN" run --read-only --tmpfs /tmp --hostname sechost husk-it:local -- /hello security 2>"$work/sec_err") || { echo "FAIL: security run failed" >&2; cat "$work/sec_err" >&2; exit 1; }
for token in "capeff=0 capprm=0" "nnp=1" "seccomp=2" "unshare_errno=1" "userns_errno=1" "rotest_errno=30" "tmpwrite=1"; do
    case "$sec_out" in
        *"$token"*) ;;
        *) echo "FAIL: security output missing '$token': $sec_out" >&2; exit 1 ;;
    esac
done

step="hardening: cgroup limits"
"$BIN" run -d --name limited --memory 64m --cpus 0.5 --pids-limit 32 husk-it:local -- /hello sleep >/dev/null || { echo "FAIL: limited run -d failed" >&2; exit 1; }
wait_state running limited
cg="/sys/fs/cgroup/husk/limited"
if [ "$(cat "$cg/memory.max" 2>/dev/null || true)" != "67108864" ]; then echo "FAIL: memory.max not applied" >&2; exit 1; fi
if [ "$(cat "$cg/pids.max" 2>/dev/null || true)" != "32" ]; then echo "FAIL: pids.max not applied" >&2; exit 1; fi
if [ "$(cat "$cg/cpu.max" 2>/dev/null || true)" != "50000 100000" ]; then echo "FAIL: cpu.max not applied" >&2; exit 1; fi
"$BIN" stop limited >/dev/null || { echo "FAIL: stop limited failed" >&2; exit 1; }
wait_state exited limited
"$BIN" rm limited >/dev/null || { echo "FAIL: rm limited failed" >&2; exit 1; }
if [ -d "$cg" ]; then echo "FAIL: cgroup dir was not removed" >&2; exit 1; fi

step="bridge network + port publishing"
if command -v curl >/dev/null 2>&1; then
    port=$((20000 + ($$ % 10000)))
    "$BIN" run -d --name netsvc --network bridge -p "$port:8080/tcp" husk-it:local -- /netserver 8080 >/dev/null || { echo "FAIL: run -d bridge failed" >&2; exit 1; }
    wait_state running netsvc
    grep -q '"network":"bridge"' "$HUSK_HOME/containers/netsvc/config.json" || { echo "FAIL: network not stored as bridge" >&2; exit 1; }
    got=""
    tries=50
    while [ "$tries" -gt 0 ]; do
        got=$(curl -s --connect-timeout 1 --max-time 2 "http://10.88.0.1:$port/" 2>/dev/null || true)
        [ "$got" = "pong" ] && break
        tries=$((tries - 1))
        sleep 0.1
    done
    if [ "$got" != "pong" ]; then
        echo "FAIL: published port did not reach container (got '$got')" >&2
        cat "$HUSK_HOME/containers/netsvc/state.json" >&2 || true
        cat "$HUSK_HOME/containers/netsvc/output.log" >&2 || true
        exit 1
    fi
    "$BIN" stop netsvc >/dev/null || { echo "FAIL: stop netsvc failed" >&2; exit 1; }
    wait_state exited netsvc
    "$BIN" rm netsvc >/dev/null || { echo "FAIL: rm netsvc failed" >&2; exit 1; }
    step="network cleanup"
    "$BIN" network cleanup >/dev/null || { echo "FAIL: network cleanup failed" >&2; exit 1; }
    if [ -d /sys/class/net/husk0 ]; then
        echo "FAIL: bridge husk0 still exists after network cleanup" >&2
        exit 1
    fi
else
    echo "SKIP bridge network check: curl not installed"
fi

step="done"
echo "ok: husk integration passed"
