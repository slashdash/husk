#!/bin/sh
# Smoke test the Docker Engine API compatibility daemon with the stock docker CLI.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
resolve_bin "$@"
if ! command -v docker >/dev/null 2>&1; then
    echo "SKIP: docker CLI not installed" >&2
    exit 77
fi
CC=$(find_cc) || { echo "no clang found: set CC or BLOOD_CC" >&2; exit 2; }

step="setup"
mkdir -p target
work=$(mktemp -d "$PWD/target/husk-docker.XXXXXX")
dpid=""
rpid=""
fpid=""
gpid=""
cleanup() {
    status=$?
    if [ -n "$rpid" ]; then kill "$rpid" 2>/dev/null || true; fi
    if [ -n "$fpid" ]; then kill "$fpid" 2>/dev/null || true; fi
    if [ -n "$gpid" ]; then kill "$gpid" 2>/dev/null || true; fi
    if [ -n "$dpid" ]; then
        kill -9 "$dpid" 2>/dev/null || true
        pkill -P "$dpid" 2>/dev/null || true
    fi
    if [ "$status" -ne 0 ]; then echo "FAIL: docker integration exited $status during: $step" >&2; fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/ctx/bin"
compile_fixture sh "$work/ctx/bin/sh"
compile_fixture hello "$work/ctx/hello"
compile_fixture netserver "$work/ctx/netserver"
compile_fixture netclient "$work/ctx/netclient"
printf 'FROM scratch\nCOPY hello /hello\nCOPY bin/sh /bin/sh\nCOPY netserver /netserver\nCOPY netclient /netclient\nUSER 1000:1000\n' > "$work/ctx/Dockerfile"
export BPACK_STORE="$work/store"
export HUSK_HOME="$work/home"
"$BIN" build -t demo:local "$work/ctx" >/dev/null 2>&1 || { echo "FAIL: image build failed" >&2; exit 1; }
sock="$work/docker.sock"
step="start daemon"
"$BIN" daemon --socket "$sock" >"$work/daemon.log" 2>&1 &
dpid=$!
for i in $(seq 1 100); do [ -S "$sock" ] && break; sleep 0.05; done
[ -S "$sock" ] || { echo "FAIL: daemon socket not created" >&2; cat "$work/daemon.log" >&2; exit 1; }
export DOCKER_HOST="unix://$sock"

if command -v curl >/dev/null 2>&1; then
    curl -sf --unix-socket "$sock" http://localhost/metrics | grep -q '^husk_up 1$' || { echo "FAIL: daemon /metrics endpoint" >&2; exit 1; }
fi

step="docker version/info/images"
docker version >/dev/null || { echo "FAIL: docker version" >&2; exit 1; }
docker version | grep -q 'husk' || { echo "FAIL: version missing daemon name" >&2; exit 1; }
docker info >/dev/null || { echo "FAIL: docker info" >&2; exit 1; }
docker images | grep -q 'demo:local' || { echo "FAIL: docker images missing demo:local" >&2; exit 1; }

step="docker run -d / ps / logs / stop / rm"
out=$(docker run -d --name dtest demo:local /hello sleep) || { echo "FAIL: docker run -d" >&2; exit 1; }
[ "$out" = "dtest" ] || { echo "FAIL: unexpected container id: $out" >&2; exit 1; }
docker ps | grep -q 'dtest' || { echo "FAIL: docker ps missing dtest" >&2; exit 1; }
tries=100
while [ "$tries" -gt 0 ]; do
    if docker logs dtest 2>/dev/null | grep -q 'sleeper ready'; then break; fi
    tries=$((tries - 1)); sleep 0.05
done
docker logs dtest | grep -q 'sleeper ready' || { echo "FAIL: docker logs" >&2; exit 1; }
docker inspect dtest | grep -q '"Running": true' || { echo "FAIL: docker inspect" >&2; exit 1; }
docker stop dtest >/dev/null || { echo "FAIL: docker stop" >&2; exit 1; }
log="$HUSK_HOME/containers/dtest/output.log"
dd if=/dev/zero of="$log" bs=65537 count=3 2>/dev/null
printf 'end\n' >> "$log"
docker logs dtest > "$work/log-copy"
cmp "$log" "$work/log-copy"
docker rm dtest >/dev/null || { echo "FAIL: docker rm" >&2; exit 1; }

step="docker restart policies"
set +e
docker run --name restfail --restart on-failure:2 demo:local /hello 7 >/dev/null 2>&1
restart_rc=$?
set -e
[ "$restart_rc" -eq 7 ] || { echo "FAIL: restart on-failure exit expected 7, got $restart_rc" >&2; exit 1; }
wait_until 100 0.05 grep -q '"exit_code":7' "$HUSK_HOME/containers/restfail/state.json" || true
grep -q '"restart_count":2' "$HUSK_HOME/containers/restfail/state.json" || { echo "FAIL: on-failure:2 restart count mismatch" >&2; cat "$HUSK_HOME/containers/restfail/state.json" >&2; exit 1; }
docker inspect restfail | grep -q '"RestartCount": 2' || { echo "FAIL: docker inspect RestartCount" >&2; exit 1; }
docker rm restfail >/dev/null
docker run -d --name restalways --restart always demo:local /hello sleep >/dev/null || { echo "FAIL: run always" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/restalways/state.json" || true
docker stop restalways >/dev/null || { echo "FAIL: stop restart always" >&2; exit 1; }
grep -q '"status":"exited"' "$HUSK_HOME/containers/restalways/state.json" || { echo "FAIL: stop did not cancel restart policy" >&2; exit 1; }
sleep 0.3
grep -q '"status":"exited"' "$HUSK_HOME/containers/restalways/state.json" || { echo "FAIL: stopped container restarted" >&2; exit 1; }
docker rm restalways >/dev/null

step="docker events"
timeout -k 1 3 docker events > "$work/events.out" 2>"$work/events.err" &
evpid=$!
sleep 0.25
docker run --rm --name evdemo demo:local /hello >/dev/null
docker run --rm --name evlabel --label app=evweb demo:local /hello >/dev/null
docker run --rm --name evother demo:local /hello >/dev/null
docker volume create evvol >/dev/null
docker volume rm evvol >/dev/null
sleep 0.25
kill "$evpid" 2>/dev/null || true
wait "$evpid" 2>/dev/null || true
for token in "container create evdemo" "container start evdemo" "container die evdemo" "container destroy evdemo" "volume create evvol" "volume destroy evvol"; do
    if ! grep -q "$token" "$work/events.out"; then
        echo "FAIL: docker events missing '$token'" >&2
        cat "$work/events.out" >&2
        exit 1
    fi
done
timeout -k 1 2 docker events --filter type=container --filter event=start > "$work/events-filter.out" 2>"$work/events-filter.err" &
evpid=$!
sleep 0.25
docker run --rm --name evfilter demo:local /hello >/dev/null
sleep 0.25
kill "$evpid" 2>/dev/null || true
wait "$evpid" 2>/dev/null || true
grep -q 'container start evfilter' "$work/events-filter.out" || { echo "FAIL: filtered docker events missing start" >&2; cat "$work/events-filter.out" >&2; exit 1; }
if grep -q 'container create evfilter' "$work/events-filter.out"; then echo "FAIL: filtered docker events included create" >&2; exit 1; fi
sleep 1.2
timeout -k 2 5 docker events --since 1h --until 1s --filter label=app=evweb > "$work/events-history.out" 2>"$work/events-history.err" || true
grep -q 'container start evlabel' "$work/events-history.out" || { echo "FAIL: historical label-filtered events missing evlabel" >&2; cat "$work/events-history.out" >&2; cat "$work/events-history.err" >&2; exit 1; }
if grep -q 'evother' "$work/events-history.out"; then echo "FAIL: label-filtered events included evother" >&2; exit 1; fi
if grep -q 'container start evdemo' "$work/events-history.out"; then echo "FAIL: label-filtered events included unlabeled evdemo" >&2; exit 1; fi

step="docker run foreground"
out=$(docker run --name fg demo:local /hello) || { echo "FAIL: docker run foreground" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=2 ppid=1' || { echo "FAIL: foreground output: $out" >&2; exit 1; }
docker rm fg >/dev/null || { echo "FAIL: rm fg" >&2; exit 1; }

step="docker exec"
docker run -d --name dextra --tmpfs /tmp demo:local /hello sleep >/dev/null || { echo "FAIL: docker run -d for exec" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/dextra/state.json" || true
out=$(docker exec dextra /hello) || { echo "FAIL: docker exec" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: docker exec output: $out" >&2; exit 1; }
set +e
docker exec dextra /hello 7 >/dev/null
exec_rc=$?
set -e
[ "$exec_rc" -eq 7 ] || { echo "FAIL: docker exec exit status expected 7, got $exec_rc" >&2; exit 1; }
docker exec dextra /hello write /tmp/execfile exec-data >/dev/null || { echo "FAIL: docker exec write" >&2; exit 1; }
out=$(docker exec dextra /hello read /tmp/execfile) || { echo "FAIL: docker exec read" >&2; exit 1; }
[ "$out" = "exec-data" ] || { echo "FAIL: docker exec read mismatch: $out" >&2; exit 1; }
docker stop dextra >/dev/null || { echo "FAIL: stop dextra" >&2; exit 1; }
docker rm dextra >/dev/null || { echo "FAIL: rm dextra" >&2; exit 1; }
set +e
docker exec dextra /hello >/dev/null 2>"$work/exec_stopped.err"
stopped_rc=$?
set -e
[ "$stopped_rc" -ne 0 ] || { echo "FAIL: docker exec on removed container succeeded" >&2; exit 1; }

step="docker tty interactive"
if command -v script >/dev/null 2>&1; then
    out=$(printf 'ping\nq\n' | timeout -k 2 15 script -qec "docker run --rm -it --name ttyrun demo:local /hello stdin" /dev/null 2>&1) || { echo "FAIL: docker run -it" >&2; echo "$out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'tty=1' || { echo "FAIL: docker run -it isatty: $out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'got:ping' || { echo "FAIL: docker run -it stdin: $out" >&2; exit 1; }
fi
if command -v script >/dev/null 2>&1; then
    out=$(printf 'pipe\nq\n' | timeout -k 2 15 docker run --rm -i --name ttyin demo:local /hello stdin 2>&1) || { echo "FAIL: docker run -i" >&2; echo "$out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'tty=0' || { echo "FAIL: docker run -i isatty: $out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'got:pipe' || { echo "FAIL: docker run -i stdin: $out" >&2; exit 1; }
fi
docker run -d --name ttyexec demo:local /hello sleep >/dev/null || { echo "FAIL: run ttyexec" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/ttyexec/state.json" || true
if command -v script >/dev/null 2>&1; then
    out=$(printf 'execin\nq\n' | timeout -k 2 15 script -qec "docker exec -it ttyexec /hello stdin" /dev/null 2>&1) || { echo "FAIL: docker exec -it" >&2; echo "$out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'tty=1' || { echo "FAIL: docker exec -it isatty: $out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'got:execin' || { echo "FAIL: docker exec -it stdin: $out" >&2; exit 1; }
fi
out=$(printf 'execi\nq\n' | timeout -k 2 15 docker exec -i ttyexec /hello stdin 2>&1) || { echo "FAIL: docker exec -i" >&2; echo "$out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'got:execi' || { echo "FAIL: docker exec -i stdin: $out" >&2; exit 1; }
docker exec -d ttyexec /hello stdin </dev/null >/dev/null 2>&1 || { echo "FAIL: docker exec -d" >&2; exit 1; }
if command -v python3 >/dev/null 2>&1; then
    out=$(timeout -k 2 15 python3 tests/fixtures/pty_run.py 31 101 -- docker run --rm -it --name ttyresize demo:local /hello size 2>&1) || { echo "FAIL: docker run -it resize" >&2; echo "$out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'size=31x101 tty=1' || { echo "FAIL: docker run resize output: $out" >&2; exit 1; }
    out=$(timeout -k 2 15 python3 tests/fixtures/pty_run.py 33 111 -- docker exec -it ttyexec /hello size 2>&1) || { echo "FAIL: docker exec -it resize" >&2; echo "$out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'size=33x111 tty=1' || { echo "FAIL: docker exec resize output: $out" >&2; exit 1; }
fi
docker stop ttyexec >/dev/null || { echo "FAIL: stop ttyexec" >&2; exit 1; }
docker rm ttyexec >/dev/null || { echo "FAIL: rm ttyexec" >&2; exit 1; }

step="docker labels, networks, and health"
docker run --rm --label app=web --label env=dev demo:local /hello >/dev/null || { echo "FAIL: docker run with labels" >&2; exit 1; }
docker run -d --name lbl --label app=web --label env=prod demo:local /hello sleep >/dev/null || { echo "FAIL: docker run -d labeled" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/lbl/state.json" || true
docker inspect lbl | grep -q '"env": "prod"' || { echo "FAIL: inspect labels missing" >&2; exit 1; }
[ "$(docker ps --filter label=env=prod --format '{{.Names}}')" = "lbl" ] || { echo "FAIL: label filter include" >&2; exit 1; }
[ -z "$(docker ps --filter label=env=dev --format '{{.Names}}')" ] || { echo "FAIL: label filter exclude" >&2; exit 1; }
docker rm -f lbl >/dev/null
docker network create --label owner=test testnet >/dev/null || { echo "FAIL: network create" >&2; exit 1; }
docker network ls | grep -q testnet || { echo "FAIL: network ls" >&2; exit 1; }
docker network inspect testnet | grep -q '"owner": "test"' || { echo "FAIL: network inspect labels" >&2; exit 1; }
docker network create testnet >/dev/null 2>&1 && { echo "FAIL: duplicate network create" >&2; exit 1; }
if command -v pasta >/dev/null 2>&1 || command -v slirp4netns >/dev/null 2>&1; then
    docker run -d --name netc --network testnet demo:local /hello sleep >/dev/null || { echo "FAIL: custom network run" >&2; exit 1; }
    wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/netc/state.json" || true
    docker inspect netc | grep -q '"NetworkMode": "testnet"' || { echo "FAIL: custom network inspect" >&2; exit 1; }
    docker network rm testnet >/dev/null 2>&1 && { echo "FAIL: removed active network" >&2; exit 1; }
    docker network create testnet2 >/dev/null || { echo "FAIL: second network create" >&2; exit 1; }
    docker network connect testnet2 netc || { echo "FAIL: live network connect API" >&2; exit 1; }
    docker network inspect testnet2 | grep -q 'netc' || { echo "FAIL: connected container missing from network inspect" >&2; exit 1; }
    docker inspect netc | grep -q 'testnet2' || { echo "FAIL: connected network missing from container inspect" >&2; exit 1; }
    docker network disconnect testnet2 netc || { echo "FAIL: live network disconnect API" >&2; exit 1; }
    if docker network inspect testnet2 | grep -q 'netc'; then echo "FAIL: disconnected container still in network inspect" >&2; exit 1; fi
    docker network rm testnet2 >/dev/null || { echo "FAIL: remove second network" >&2; exit 1; }
    docker rm -f netc >/dev/null
else
    docker run -d --name netc demo:local /hello sleep >/dev/null || { echo "FAIL: container for network connect" >&2; exit 1; }
    docker network connect testnet netc || { echo "FAIL: network connect" >&2; exit 1; }
    docker network rm testnet >/dev/null 2>&1 && { echo "FAIL: removed active network" >&2; exit 1; }
    docker network disconnect testnet netc || { echo "FAIL: network disconnect" >&2; exit 1; }
    docker rm -f netc >/dev/null
fi
docker network rm testnet >/dev/null || { echo "FAIL: network rm" >&2; exit 1; }
docker network rm bridge >/dev/null 2>&1 && { echo "FAIL: removed built-in network" >&2; exit 1; }
docker run -d --name healthc --health-cmd /hello --health-interval 100ms --health-timeout 1s --health-retries 2 demo:local /hello sleep >/dev/null || { echo "FAIL: health run" >&2; exit 1; }
tries=200
while [ "$tries" -gt 0 ]; do
    st=$(docker inspect --format '{{.State.Health.Status}}' healthc 2>/dev/null || true)
    if [ "$st" = "healthy" ]; then break; fi
    tries=$((tries - 1)); sleep 0.05
done
[ "$(docker inspect --format '{{.State.Health.Status}}' healthc 2>/dev/null || true)" = "healthy" ] || { echo "FAIL: health status not healthy" >&2; docker inspect healthc >&2 || true; exit 1; }
docker rm -f healthc >/dev/null
docker run -d --name unhealthc --health-cmd "/hello 7" --health-interval 100ms --health-timeout 1s --health-retries 2 demo:local /hello sleep >/dev/null || { echo "FAIL: unhealthy run" >&2; exit 1; }
tries=200
while [ "$tries" -gt 0 ]; do
    st=$(docker inspect --format '{{.State.Health.Status}}' unhealthc 2>/dev/null || true)
    if [ "$st" = "unhealthy" ]; then break; fi
    tries=$((tries - 1)); sleep 0.05
done
[ "$(docker inspect --format '{{.State.Health.Status}}' unhealthc 2>/dev/null || true)" = "unhealthy" ] || { echo "FAIL: health status not unhealthy" >&2; docker inspect unhealthc >&2 || true; exit 1; }
docker rm -f unhealthc >/dev/null

step="docker run --rm"
out=$(docker run --rm --name rmfg demo:local /hello) || { echo "FAIL: docker run --rm foreground" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: --rm foreground output: $out" >&2; exit 1; }
[ ! -d "$HUSK_HOME/containers/rmfg" ] || { echo "FAIL: --rm foreground left container dir" >&2; exit 1; }
if docker ps -a | grep -q rmfg; then echo "FAIL: --rm foreground container still listed" >&2; exit 1; fi
docker run -d --rm --name rmd demo:local /hello >/dev/null || { echo "FAIL: docker run -d --rm" >&2; exit 1; }
wait_until 200 0.05 test ! -d "$HUSK_HOME/containers/rmd" || true
[ ! -d "$HUSK_HOME/containers/rmd" ] || { echo "FAIL: --rm detached container not removed" >&2; exit 1; }
if docker ps -a | grep -q rmd; then echo "FAIL: --rm detached container still listed" >&2; exit 1; fi

step="docker build (default BuildKit shim)"
# An unsuccessful /grpc probe makes buildx silently bootstrap a separate
# BuildKit container. Fail before pulling an image or running another daemon.
if ! docker buildx inspect default | grep -Eq '^Driver:[[:space:]]+docker[[:space:]]*$'; then
    echo "FAIL: buildx did not select the daemon's built-in docker driver" >&2
    exit 1
fi
mkdir -p "$work/buildctx"
cp "$work/ctx/hello" "$work/buildctx/hello"
printf 'FROM scratch\nCOPY hello /built-hello\nUSER 1000:1000\n' > "$work/buildctx/Dockerfile"
printf 'FROM scratch\nCOPY hello /alt-hello\nUSER 1000:1000\n' > "$work/buildctx/Dockerfile.alt"
if ! env -u DOCKER_BUILDKIT docker build -t built:local -t built:alt --iidfile "$work/build.iid" "$work/buildctx" >"$work/build.out" 2>&1; then
    echo "FAIL: default docker build" >&2
    cat "$work/build.out" >&2
    exit 1
fi
grep -q '^sha256:' "$work/build.iid" || { echo "FAIL: docker build --iidfile" >&2; exit 1; }
docker images | grep -q 'built:local' || { echo "FAIL: docker images missing built:local" >&2; exit 1; }
docker images | grep -q 'built:alt' || { echo "FAIL: docker images missing built:alt" >&2; exit 1; }
out=$(docker run --rm --name builtrun built:local /built-hello) || { echo "FAIL: run built image" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: built image output: $out" >&2; exit 1; }
[ ! -d "$HUSK_HOME/containers/builtrun" ] || { echo "FAIL: --rm built run left container dir" >&2; exit 1; }
out=$(docker run --rm --name buildalt built:alt /built-hello) || { echo "FAIL: run second tagged image" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: second tag image output: $out" >&2; exit 1; }
if ! env -u DOCKER_BUILDKIT docker build -f "$work/buildctx/Dockerfile.alt" -t altfile:local "$work/buildctx" >"$work/build-alt.out" 2>&1; then
    echo "FAIL: default docker build -f" >&2
    cat "$work/build-alt.out" >&2
    exit 1
fi
out=$(docker run --rm --name buildaltfile altfile:local /alt-hello) || { echo "FAIL: run -f built image" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: -f built image output: $out" >&2; exit 1; }
if ! printf 'FROM scratch\nCOPY hello /stdin-hello\nUSER 1000:1000\n' | env -u DOCKER_BUILDKIT docker build -f - -t stdinfile:local "$work/buildctx" >"$work/build-stdin.out" 2>&1; then
    echo "FAIL: default docker build -f - (filesync dockerfile)" >&2
    cat "$work/build-stdin.out" >&2
    exit 1
fi
out=$(docker run --rm --name buildstdinfile stdinfile:local /stdin-hello) || { echo "FAIL: run stdin Dockerfile image" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: stdin Dockerfile output: $out" >&2; exit 1; }
step="docker build local and tar exporters"
if ! env -u DOCKER_BUILDKIT docker build --progress=plain -o "type=local,dest=$work/localout" -t exp:local "$work/buildctx" >"$work/build-local.out" 2>&1; then
    echo "FAIL: docker build local exporter" >&2; cat "$work/build-local.out" >&2; exit 1
fi
[ -x "$work/localout/built-hello" ] || { echo "FAIL: local exporter missing executable" >&2; ls -lR "$work/localout" >&2; exit 1; }
out=$("$work/localout/built-hello") || { echo "FAIL: run local exporter output" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: local exporter output: $out" >&2; exit 1; }
if ! env -u DOCKER_BUILDKIT docker build --progress=plain -o "type=tar,dest=$work/export.tar" "$work/buildctx" >"$work/build-tar.out" 2>&1; then
    echo "FAIL: docker build tar exporter" >&2; cat "$work/build-tar.out" >&2; exit 1
fi
mkdir -p "$work/tarout"
tar -xf "$work/export.tar" -C "$work/tarout" || { echo "FAIL: extract tar exporter output" >&2; exit 1; }
[ -x "$work/tarout/built-hello" ] || { echo "FAIL: tar exporter missing executable" >&2; exit 1; }
out=$("$work/tarout/built-hello") || { echo "FAIL: run tar exporter output" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: tar exporter output: $out" >&2; exit 1; }
step="docker build stdin tar context"
if ! tar -cf - -C "$work/buildctx" . | env -u DOCKER_BUILDKIT docker build -t stdinctx:local - >"$work/build-stdinctx.out" 2>&1; then
    echo "FAIL: docker build stdin tar context" >&2; cat "$work/build-stdinctx.out" >&2; exit 1
fi
out=$(docker run --rm --name buildstdinctx stdinctx:local /built-hello) || { echo "FAIL: run stdin tar context image" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: stdin tar context output: $out" >&2; exit 1; }
if command -v python3 >/dev/null 2>&1; then
    step="docker build --push with fake registry"
    mkdir -p "$work/buildregistry"
    python3 tests/fixtures/fake_registry.py "$work/buildregistry" "$work/buildregport" >"$work/buildregistry.log" 2>&1 &
    rpid=$!
    i=0
    while [ ! -s "$work/buildregport" ] && [ "$i" -lt 100 ]; do i=$((i+1)); sleep 0.05; done
    [ -s "$work/buildregport" ] || { echo "FAIL: fake registry did not start" >&2; cat "$work/buildregistry.log" >&2; exit 1; }
    regport=$(cat "$work/buildregport")
    if ! env -u DOCKER_BUILDKIT docker build --progress=plain --push -t "127.0.0.1:$regport/test/pushedimage:v1" "$work/buildctx" >"$work/build-push.out" 2>&1; then
        echo "FAIL: docker build --push" >&2; cat "$work/build-push.out" >&2; exit 1
    fi
    [ -s "$work/buildregistry/test_pushedimage/manifests/v1" ] || { echo "FAIL: docker build --push did not store manifest" >&2; exit 1; }
    kill "$rpid" 2>/dev/null || true; wait "$rpid" 2>/dev/null || true; rpid=""
    step="docker build remote HTTP and git contexts"
    mkdir -p "$work/remote"
    tar -C "$work/buildctx" -czf "$work/remote/context.tar.gz" .
    python3 tests/fixtures/file_server.py "$work/remote" "$work/fileport" >"$work/fileserver.log" 2>&1 &
    fpid=$!
    i=0
    while [ ! -s "$work/fileport" ] && [ "$i" -lt 100 ]; do i=$((i+1)); sleep 0.05; done
    [ -s "$work/fileport" ] || { echo "FAIL: file server did not start" >&2; cat "$work/fileserver.log" >&2; exit 1; }
    fileport=$(cat "$work/fileport")
    if ! env -u DOCKER_BUILDKIT docker build --progress=plain --policy disabled=true -t remoteimg:local "http://127.0.0.1:$fileport/context.tar.gz" >"$work/build-remote.out" 2>&1; then
        echo "FAIL: docker build remote HTTP context" >&2; cat "$work/build-remote.out" >&2; exit 1
    fi
    out=$(docker run --rm --name buildremote remoteimg:local /built-hello) || { echo "FAIL: run remote HTTP context image" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: remote context output: $out" >&2; exit 1; }
    kill "$fpid" 2>/dev/null || true; wait "$fpid" 2>/dev/null || true; fpid=""
    if command -v git >/dev/null 2>&1 && [ -x /usr/lib/git-core/git-daemon ]; then
        mkdir -p "$work/gitsrc/sub" "$work/gitroot"
        cp "$work/buildctx/hello" "$work/gitsrc/sub/hello"
        printf 'FROM scratch\nCOPY hello /hello\nUSER 1000:1000\n' > "$work/gitsrc/sub/Dockerfile"
        git init -q -b main "$work/gitsrc"
        git -C "$work/gitsrc" add -A
        git -C "$work/gitsrc" -c user.email=test@example.invalid -c user.name=test commit -qm init
        git clone -q --bare "$work/gitsrc" "$work/gitroot/repo.git"
        gitport=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
        /usr/lib/git-core/git-daemon --reuseaddr --base-path="$work/gitroot" --export-all --port="$gitport" --listen=127.0.0.1 "$work/gitroot" >"$work/gitdaemon.log" 2>&1 &
        gpid=$!
        i=0
        while [ "$i" -lt 100 ]; do
            if git ls-remote "git://127.0.0.1:$gitport/repo.git" >/dev/null 2>&1; then break; fi
            i=$((i+1)); sleep 0.05
        done
        if ! env -u DOCKER_BUILDKIT docker build --progress=plain --policy disabled=true -t gitimg:local "git://127.0.0.1:$gitport/repo.git#main:sub" >"$work/build-git.out" 2>&1; then
            echo "FAIL: docker build git context" >&2; cat "$work/build-git.out" >&2; i=$?; kill "$gpid" 2>/dev/null || true; exit 1
        fi
        out=$(docker run --rm --name buildgit gitimg:local /hello) || { echo "FAIL: run git context image" >&2; exit 1; }
        printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: git context output: $out" >&2; exit 1; }
        kill "$gpid" 2>/dev/null || true; wait "$gpid" 2>/dev/null || true; gpid=""
    fi
fi

step="docker build (legacy /build endpoint)"
if ! DOCKER_BUILDKIT=0 docker build -t legacy:local "$work/buildctx" >"$work/build-legacy.out" 2>&1; then
    echo "FAIL: legacy docker build" >&2
    cat "$work/build-legacy.out" >&2
    exit 1
fi
docker images | grep -q 'legacy:local' || { echo "FAIL: docker images missing legacy:local" >&2; exit 1; }
out=$(docker run --rm --name legacyrun legacy:local /built-hello) || { echo "FAIL: run legacy-built image" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: legacy built image output: $out" >&2; exit 1; }

step="docker volumes and bind mounts"
docker volume create demo-vol >/dev/null || { echo "FAIL: docker volume create" >&2; exit 1; }
docker run --name dv -v demo-vol:/data demo:local /hello write /data/msg docker-vol >/dev/null || { echo "FAIL: docker run named volume" >&2; exit 1; }
docker inspect dv | grep -q '"Type": "volume"' || { echo "FAIL: docker inspect missing volume mount" >&2; exit 1; }
out=$(docker run --name dvread -v demo-vol:/data:ro demo:local /hello read /data/msg) || { echo "FAIL: docker run read-only volume" >&2; exit 1; }
[ "$out" = "docker-vol" ] || { echo "FAIL: docker volume read mismatch: $out" >&2; exit 1; }
set +e
docker run --name dvro -v demo-vol:/data:ro demo:local /hello write /data/no x >"$work/ro_out" 2>"$work/ro_err"
ro_rc=$?
set -e
if [ "$ro_rc" -eq 0 ] || ! cat "$work/ro_out" "$work/ro_err" | grep -q 'Read-only file system'; then
    echo "FAIL: docker write to read-only volume was not rejected" >&2
    exit 1
fi
mkdir -p "$work/binddir"
chmod 777 "$work/binddir"
docker run --name db -v "$work/binddir:/data" demo:local /hello write /data/bindfile bind-vol >/dev/null || { echo "FAIL: docker run bind mount" >&2; exit 1; }
[ "$(cat "$work/binddir/bindfile" 2>/dev/null || true)" = "bind-vol" ] || { echo "FAIL: docker bind mount did not write host file" >&2; exit 1; }
printf 'bindfile' > "$work/bindfile"
out=$(docker run --name dbfile --mount type=bind,source="$work/bindfile",target=/data/file,readonly demo:local /hello read /data/file) || { echo "FAIL: docker run --mount bind file" >&2; exit 1; }
[ "$out" = "bindfile" ] || { echo "FAIL: docker bind file read mismatch: $out" >&2; exit 1; }
docker rm dv dvread dvro db dbfile >/dev/null || { echo "FAIL: docker rm volume containers" >&2; exit 1; }
docker volume ls | grep -q demo-vol || { echo "FAIL: docker volume ls missing demo-vol" >&2; exit 1; }
docker volume inspect demo-vol >/dev/null || { echo "FAIL: docker volume inspect" >&2; exit 1; }
docker volume rm demo-vol >/dev/null || { echo "FAIL: docker volume rm" >&2; exit 1; }

if command -v pasta >/dev/null 2>&1 || command -v slirp4netns >/dev/null 2>&1; then
    step="docker run -d bridge published port"
    out=$(docker run -d -p 18089:8080 --name dnet demo:local /netserver 8080) || { echo "FAIL: docker run -d bridge" >&2; exit 1; }
    [ "$out" = "dnet" ] || { echo "FAIL: unexpected bridge container id: $out" >&2; exit 1; }
    if ! wait_until 200 0.05 "$work/ctx/netclient" 127.0.0.1 18089; then
        echo "FAIL: docker published port 18089 is not reachable" >&2
        cat "$HUSK_HOME/containers/dnet/network.log" >&2 || true
        exit 1
    fi
    docker stop dnet >/dev/null || { echo "FAIL: docker stop dnet" >&2; exit 1; }
    docker rm dnet >/dev/null || { echo "FAIL: docker rm dnet" >&2; exit 1; }
fi

step="docker log drivers"
docker run -d --name dlognone --log-driver none demo:local /hello spam >/dev/null || { echo "FAIL: docker log-driver none run" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"exited"' "$HUSK_HOME/containers/dlognone/state.json" || true
if [ -s "$HUSK_HOME/containers/dlognone/output.log" ]; then echo "FAIL: docker log-driver none wrote log" >&2; exit 1; fi
docker inspect dlognone | grep -q '"Type": "none"' || { echo "FAIL: docker inspect log driver" >&2; exit 1; }
docker rm dlognone >/dev/null
docker run -d --name dlog2 --log-opt max-size=512 --log-opt max-file=2 demo:local /hello spam >/dev/null || { echo "FAIL: docker log opts run" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"exited"' "$HUSK_HOME/containers/dlog2/state.json" || true
[ -f "$HUSK_HOME/containers/dlog2/output.log.2" ] || { echo "FAIL: docker log max-file backups missing" >&2; exit 1; }
docker rm dlog2 >/dev/null

step="docker top, stats, pause/unpause, rename, restart"
out=$(docker run -d --name dctl demo:local /hello sleep) || { echo "FAIL: docker run dctl" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/dctl/state.json" || true
docker top dctl | grep -q '/hello sleep' || { echo "FAIL: docker top" >&2; exit 1; }
docker stats --no-stream dctl | grep -q 'dctl' || { echo "FAIL: docker stats" >&2; exit 1; }
docker pause dctl >/dev/null || { echo "FAIL: docker pause" >&2; exit 1; }
docker inspect dctl | grep -q '"Paused": true' || { echo "FAIL: inspect paused" >&2; exit 1; }
docker unpause dctl >/dev/null || { echo "FAIL: docker unpause" >&2; exit 1; }
docker inspect dctl | grep -q '"Paused": false' || { echo "FAIL: inspect unpaused" >&2; exit 1; }
docker restart -t 2 dctl >/dev/null || { echo "FAIL: docker restart" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/dctl/state.json" || true
docker rename dctl dctl2 >/dev/null || { echo "FAIL: docker rename running" >&2; exit 1; }
docker stop -t 2 dctl2 >/dev/null || { echo "FAIL: docker stop renamed" >&2; exit 1; }
docker rm dctl2 >/dev/null || { echo "FAIL: docker rm renamed" >&2; exit 1; }

step="docker cp, diff, commit, export, import"
docker run -d --name dfs demo:local /hello sleep >/dev/null || { echo "FAIL: run dfs" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/dfs/state.json" || true
docker exec dfs /hello write /dfs.txt dfs-data >/dev/null || { echo "FAIL: exec dfs write" >&2; exit 1; }
docker cp dfs:/dfs.txt "$work/dfs-out.txt" || { echo "FAIL: docker cp out" >&2; exit 1; }
[ "$(cat "$work/dfs-out.txt")" = "dfs-data" ] || { echo "FAIL: docker cp out content" >&2; exit 1; }
printf 'cp-in' > "$work/cp-in.txt"
docker cp "$work/cp-in.txt" dfs:/cp-in.txt || { echo "FAIL: docker cp in" >&2; exit 1; }
[ "$(docker exec dfs /hello read /cp-in.txt)" = "cp-in" ] || { echo "FAIL: docker cp in content" >&2; exit 1; }
docker diff dfs | grep -q 'A /dfs.txt' || { echo "FAIL: docker diff" >&2; exit 1; }
docker export -o "$work/dfs-export.tar" dfs || { echo "FAIL: docker export" >&2; exit 1; }
tar -tf "$work/dfs-export.tar" | grep -q 'dfs.txt' || { echo "FAIL: docker export content" >&2; exit 1; }
docker commit dfs dfscommit:local >/dev/null || { echo "FAIL: docker commit" >&2; exit 1; }
[ "$(docker run --rm dfscommit:local /hello read /dfs.txt)" = "dfs-data" ] || { echo "FAIL: committed content" >&2; exit 1; }
mkdir -p "$work/imp"
cp "$work/ctx/hello" "$work/imp/hello"
printf 'imp-data' > "$work/imp/data.txt"
tar -C "$work/imp" -cf "$work/dfs-import.tar" .
docker import -c 'CMD ["/hello","read","/data.txt"]' "$work/dfs-import.tar" dfsimport:local >/dev/null || { echo "FAIL: docker import" >&2; exit 1; }
[ "$(docker run --rm dfsimport:local)" = "imp-data" ] || { echo "FAIL: imported content" >&2; exit 1; }
docker rm -f dfs >/dev/null || { echo "FAIL: rm dfs" >&2; exit 1; }

if command -v python3 >/dev/null 2>&1; then
    step="docker push daemon endpoint"
    mkdir -p "$work/registry"
    python3 tests/fixtures/fake_registry.py "$work/registry" "$work/regport" >"$work/registry.log" 2>&1 &
    rpid=$!
    tries=100
    while [ ! -s "$work/regport" ] && [ "$tries" -gt 0 ]; do tries=$((tries - 1)); sleep 0.05; done
    port=$(cat "$work/regport")
    "$BIN" tag demo:local "127.0.0.1:$port/test/demo:v1" >/dev/null || { kill "$rpid" 2>/dev/null || true; echo "FAIL: tag for push" >&2; exit 1; }
    docker push "127.0.0.1:$port/test/demo:v1" >/dev/null || { kill "$rpid" 2>/dev/null || true; echo "FAIL: docker push" >&2; exit 1; }
    [ -s "$work/registry/test_demo/manifests/v1" ] || { kill "$rpid" 2>/dev/null || true; echo "FAIL: pushed manifest missing" >&2; exit 1; }
    kill "$rpid" 2>/dev/null || true
    wait "$rpid" 2>/dev/null || true
fi

step="docker save and load"
docker save -o "$work/built.tar" built:local >/dev/null || { echo "FAIL: docker save" >&2; exit 1; }
docker rmi built:local >/dev/null || { echo "FAIL: docker rmi saved image" >&2; exit 1; }
docker load -i "$work/built.tar" >"$work/load.out" 2>"$work/load.err" || { echo "FAIL: docker load" >&2; cat "$work/load.err" >&2; exit 1; }
grep -q 'Loaded image: built:local' "$work/load.out" || { echo "FAIL: docker load output" >&2; cat "$work/load.out" >&2; exit 1; }
docker images | grep -q 'built:local' || { echo "FAIL: loaded image missing" >&2; exit 1; }
out=$(docker run --rm --name loadrun built:local /built-hello) || { echo "FAIL: run loaded image" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'hello pid=' || { echo "FAIL: loaded image output: $out" >&2; exit 1; }

if docker compose version >/dev/null 2>&1 &&
   { command -v pasta >/dev/null 2>&1 || command -v slirp4netns >/dev/null 2>&1; }; then
    step="docker compose"
    mkdir -p "$work/compose"
    cat > "$work/compose/compose.yaml" <<'YAML'
services:
  web:
    image: demo:local
    command: ["/hello", "sleep"]
    labels:
      app: compose-smoke
    networks:
      - appnet
    healthcheck:
      test: ["CMD", "/hello"]
      interval: 100ms
      timeout: 1s
      retries: 2
networks:
  appnet:
    labels:
      owner: compose-smoke
YAML
    (cd "$work/compose" && docker compose -p husk-smoke up -d >/dev/null 2>"$work/compose-up.err") || { echo "FAIL: docker compose up" >&2; cat "$work/compose-up.err" >&2; exit 1; }
    if ! (cd "$work/compose" && docker compose -p husk-smoke ps --format '{{.Service}} {{.Status}}') | grep -q 'web .*Up'; then
        echo "FAIL: docker compose ps missing web" >&2
        (cd "$work/compose" && docker compose -p husk-smoke ps) >&2 || true
        exit 1
    fi
    docker ps --filter label=com.docker.compose.project=husk-smoke --format '{{.Names}}' | grep -q 'husk-smoke-web-1' || { echo "FAIL: compose container labels missing" >&2; exit 1; }
    docker network ls | grep -q 'husk-smoke_appnet' || { echo "FAIL: compose network missing" >&2; exit 1; }
    (cd "$work/compose" && docker compose -p husk-smoke down >/dev/null 2>"$work/compose-down.err") || { echo "FAIL: docker compose down" >&2; cat "$work/compose-down.err" >&2; exit 1; }
    if docker ps -a | grep -q 'husk-smoke-web-1'; then echo "FAIL: compose container left behind" >&2; exit 1; fi
    if docker network ls | grep -q 'husk-smoke_appnet'; then echo "FAIL: compose network left behind" >&2; exit 1; fi
fi

echo "ok: husk docker CLI integration passed"
