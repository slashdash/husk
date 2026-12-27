#!/bin/sh
# Rootless integration smoke test for husk. Run as an ordinary user after:
#   sudo apt-get install uidmap
#   sudo ./scripts/install-userns-profile.sh target/husk
# and with /etc/subuid + /etc/subgid entries for the user.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
resolve_bin "$@"
if [ "$(id -u)" -eq 0 ]; then
    echo "run this script as an ordinary user, not root" >&2
    exit 2
fi
if ! command -v newuidmap >/dev/null 2>&1 || ! command -v newgidmap >/dev/null 2>&1; then
    echo "SKIP: uidmap package (newuidmap/newgidmap) is not installed" >&2
    echo "      sudo apt-get install -y uidmap" >&2
    exit 2
fi
user=$(id -un)
if ! grep -q "^$user:" /etc/subuid 2>/dev/null || ! grep -q "^$user:" /etc/subgid 2>/dev/null; then
    echo "SKIP: no /etc/subuid and /etc/subgid ranges for $user" >&2
    echo "      sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $user" >&2
    exit 2
fi

CC=$(find_cc) || { echo "no clang found: set CC or BLOOD_CC" >&2; exit 2; }

step="setup"
mkdir -p target
work=$(mktemp -d "$PWD/target/husk-rootless.XXXXXX")
host_server=""
host_server6=""
cleanup() {
    status=$?
    if [ -n "$host_server" ]; then kill -9 "$host_server" 2>/dev/null || true; fi
    if [ -n "$host_server6" ]; then kill -9 "$host_server6" 2>/dev/null || true; fi
    if [ -n "${HUSK_HOME:-}" ] && [ -x "$BIN" ]; then
        for c in bsvc bsvc6 bpeer bcli bpeer6 bcli6 lpeer lpeer6 lcli mntheld rcg rttyexec rexec rhealth rlog rnet1 rnet2 rconc hexec; do
            "$BIN" stop "$c" >/dev/null 2>&1 || true
            "$BIN" rm -f "$c" >/dev/null 2>&1 || true
        done
    fi
    if [ -n "${HUSK_HOME:-}" ] && [ -f "$HUSK_HOME/rootless-hub.pid" ]; then
        kill -9 "$(cat "$HUSK_HOME/rootless-hub.pid" 2>/dev/null || true)" 2>/dev/null || true
    fi
    if [ "$status" -ne 0 ]; then echo "FAIL: rootless integration exited $status during: $step" >&2; fi
    rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$work/ctx/bin"
compile_fixture sh "$work/ctx/bin/sh"
compile_fixture hello "$work/ctx/hello"
compile_fixture netserver "$work/ctx/netserver"
compile_fixture netclient "$work/ctx/netclient"
compile_fixture dnsclient "$work/ctx/dnsclient"
printf 'FROM scratch\nCOPY hello /hello\nCOPY bin/sh /bin/sh\nCOPY netserver /netserver\nCOPY netclient /netclient\nCOPY dnsclient /dnsclient\nUSER 1000:1000\n' > "$work/ctx/Dockerfile"
export BPACK_STORE="$work/store"
export HUSK_HOME="$work/home"

step="build image with USER 1000:1000"
"$BIN" build -t husk-rootless:local "$work/ctx" >/dev/null 2>&1 || { echo "FAIL: build failed" >&2; exit 1; }

step="rootless foreground run as non-root USER"
set +e
out=$("$BIN" run --hostname rbox -e HUSK_TEST=rootless husk-rootless:local -- /hello 2>"$work/err")
status=$?
set -e
if [ "$status" -ne 0 ]; then
    if grep -q 'Operation not permitted\|errno 1' "$work/err"; then
        echo "SKIP: rootless namespaces are blocked on this host:" >&2
        cat "$work/err" >&2
        echo "      install the AppArmor profile with: sudo ./scripts/install-userns-profile.sh $BIN" >&2
        exit 77
    fi
    echo "FAIL: rootless run exited $status" >&2
    cat "$work/err" >&2
    printf '%s\n' "$out" >&2
    exit 1
fi
expected='hello pid=2 ppid=1 uid=1000 gid=1000 host=rbox cwd=/ msg=rootless osrelease=0 marker=-'
if [ "$out" != "$expected" ]; then
    echo "FAIL: expected: $expected" >&2
    echo "      got:      $out" >&2
    exit 1
fi

step="rootless network modes"
none_out=$("$BIN" run --network none --hostname nbox husk-rootless:local -- /hello netcheck 2>"$work/net_err") || { echo "FAIL: --network none run failed" >&2; cat "$work/net_err" >&2; exit 1; }
if [ "$none_out" != "ifaces=0" ]; then
    echo "FAIL: --network none expected ifaces=0, got: $none_out" >&2
    exit 1
fi
host_out=$("$BIN" run --network host --hostname nbox husk-rootless:local -- /hello netcheck 2>"$work/net_err") || { echo "FAIL: --network host run failed" >&2; cat "$work/net_err" >&2; exit 1; }
case "$host_out" in
    ifaces=0) echo "FAIL: --network host did not share host interfaces" >&2; exit 1 ;;
    ifaces=*) ;;
    *) echo "FAIL: --network host output mismatch: $host_out" >&2; exit 1 ;;
esac
step="rootless host-network exec and health command"
"$BIN" run -d --name hexec --network host --health-cmd /hello --health-interval 100ms --health-timeout 1s --health-retries 2 husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: host-network exec container run failed" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/hexec/state.json" || true
out=$("$BIN" exec hexec -- /hello 2>"$work/exec_err") || { echo "FAIL: rootless host-network exec failed" >&2; cat "$work/exec_err" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^hello pid=' || { echo "FAIL: rootless host-network exec output mismatch: $out" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"healthy"' "$HUSK_HOME/containers/hexec/health.json" || true
grep -q '"status":"healthy"' "$HUSK_HOME/containers/hexec/health.json" 2>/dev/null || { echo "FAIL: host-network health command did not become healthy" >&2; cat "$HUSK_HOME/containers/hexec/health.json" >&2 || true; exit 1; }
"$BIN" stop hexec >/dev/null; "$BIN" rm hexec >/dev/null
net_helper=""
if command -v pasta >/dev/null 2>&1; then net_helper="pasta"
elif command -v slirp4netns >/dev/null 2>&1; then net_helper="slirp4netns"
fi
if [ -n "$net_helper" ]; then
    step="rootless bridge networking ($net_helper)"
    bridge_out=$("$BIN" run --network bridge --hostname nbox husk-rootless:local -- /hello netcheck 2>"$work/net_err") || { echo "FAIL: --network bridge run failed" >&2; cat "$work/net_err" >&2; exit 1; }
    if [ "$bridge_out" != "ifaces=2" ]; then
        echo "FAIL: --network bridge expected ifaces=2 (veth + helper), got: $bridge_out" >&2
        exit 1
    fi
    step="rootless default bridge container-to-container ($net_helper)"
    "$BIN" run -d --name bpeer --hostname peerhost --network bridge husk-rootless:local -- /netserver 18095 >/dev/null || { echo "FAIL: run bridge peer" >&2; exit 1; }
    wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/bpeer/state.json" || true
    peer_ip=$(sed -n 's/.*"ip":"\([^"]*\)".*/\1/p' "$HUSK_HOME/containers/bpeer/config.json")
    [ -n "$peer_ip" ] || { echo "FAIL: bridge peer has no IP" >&2; exit 1; }
    "$BIN" run -d --name bcli --network bridge husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: run bridge client" >&2; exit 1; }
    wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/bcli/state.json" || true
    "$BIN" exec bcli -- /hello read /etc/hosts | grep -q 'bpeer' || { echo "FAIL: default bridge service discovery hosts missing peer" >&2; exit 1; }
    out=$("$BIN" exec bcli -- /netclient "$peer_ip" 18095 2>"$work/exec_err") || { echo "FAIL: default bridge switching failed" >&2; cat "$work/exec_err" >&2; exit 1; }
    if [ "$out" != "pong" ]; then
        echo "FAIL: default bridge switching expected pong, got: $out" >&2
        exit 1
    fi
    "$BIN" exec bcli -- /hello read /etc/resolv.conf | grep -qx 'nameserver 127.0.0.11' || { echo "FAIL: container resolv.conf does not use embedded DNS" >&2; exit 1; }
    out=$("$BIN" exec bcli -- /dnsclient 127.0.0.11 bpeer A 2>"$work/exec_err") || { echo "FAIL: embedded DNS lookup by container name failed" >&2; cat "$work/exec_err" >&2; exit 1; }
    if [ "$out" != "$peer_ip" ]; then echo "FAIL: embedded DNS name lookup expected $peer_ip, got: $out" >&2; exit 1; fi
    out=$("$BIN" exec bcli -- /dnsclient 127.0.0.11 peerhost A 2>"$work/exec_err") || { echo "FAIL: embedded DNS lookup by hostname failed" >&2; cat "$work/exec_err" >&2; exit 1; }
    if [ "$out" != "$peer_ip" ]; then echo "FAIL: embedded DNS hostname lookup expected $peer_ip, got: $out" >&2; exit 1; fi
    if [ -e /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" = "0" ]; then
        out=$("$BIN" exec bcli -- /dnsclient 127.0.0.11 peerhost AAAA 2>"$work/exec_err") || { echo "FAIL: embedded DNS AAAA lookup failed" >&2; cat "$work/exec_err" >&2; exit 1; }
        case "$out" in fd00:*) ;; *) echo "FAIL: embedded DNS AAAA answer unexpected: $out" >&2; exit 1 ;; esac
    fi
    "$BIN" stop bpeer >/dev/null; "$BIN" stop bcli >/dev/null
    "$BIN" rm bpeer >/dev/null; "$BIN" rm bcli >/dev/null
    if [ -e /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" = "0" ]; then
        step="rootless bridge IPv6 ($net_helper)"
        "$BIN" run -d --name bpeer6 --network bridge husk-rootless:local -- /netserver -6 18094 >/dev/null || { echo "FAIL: run IPv6 bridge peer" >&2; exit 1; }
        wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/bpeer6/state.json" || true
        peer6=$(sed -n 's/.*"ip6":"\([^"]*\)".*/\1/p' "$HUSK_HOME/containers/bpeer6/config.json")
        [ -n "$peer6" ] || { echo "FAIL: bridge peer has no IPv6 address" >&2; cat "$HUSK_HOME/containers/bpeer6/config.json" >&2; exit 1; }
        "$BIN" run -d --name bcli6 --network bridge husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: run IPv6 bridge client" >&2; exit 1; }
        wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/bcli6/state.json" || true
        out=$("$BIN" exec bcli6 -- /netclient "$peer6" 18094 2>"$work/exec_err") || { echo "FAIL: IPv6 bridge switching to $peer6 failed" >&2; cat "$work/exec_err" >&2; exit 1; }
        if [ "$out" != "pong" ]; then
            echo "FAIL: IPv6 bridge switching expected pong, got: $out" >&2
            exit 1
        fi
        "$work/ctx/netserver" -6 18093 >"$work/hostserver6.log" 2>&1 &
        host_server6=$!
        wait_until 100 0.02 "$work/ctx/netclient" ::1 18093 || true
        out=$("$BIN" exec bcli6 -- /netclient "$(if [ "$net_helper" = "pasta" ]; then echo fd00:2::2; else echo fd00::2; fi)" 18093 2>"$work/exec_err") || { echo "FAIL: outbound IPv6 via gateway failed" >&2; cat "$work/exec_err" >&2; exit 1; }
        if [ "$out" != "pong" ]; then
            echo "FAIL: outbound IPv6 expected pong, got: $out" >&2
            exit 1
        fi
        if [ "$net_helper" = "pasta" ]; then
            "$BIN" run -d --name bsvc6 --network bridge -p "[::1]:18091:8080" husk-rootless:local -- /netserver -6 8080 >/dev/null || { echo "FAIL: run IPv6 published service" >&2; exit 1; }
            wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/bsvc6/state.json" || true
            if ! wait_until 200 0.05 "$work/ctx/netclient" ::1 18091; then
                echo "FAIL: published IPv6 port 18091 is not reachable" >&2
                cat "$HUSK_HOME/containers/bsvc6/state.json" >&2 || true
                cat "$HUSK_HOME/containers/bsvc6/network.log" >&2 || true
                exit 1
            fi
            "$BIN" stop bsvc6 >/dev/null; "$BIN" rm bsvc6 >/dev/null
        fi
        "$BIN" stop bpeer6 >/dev/null; "$BIN" stop bcli6 >/dev/null
        "$BIN" rm bpeer6 >/dev/null; "$BIN" rm bcli6 >/dev/null
        kill "$host_server6" 2>/dev/null || true
        wait "$host_server6" 2>/dev/null || true
        host_server6=""
    fi
    step="rootless live network connect/disconnect ($net_helper)"
    "$BIN" network create --subnet 10.89.9.0/24 livenet >/dev/null || { echo "FAIL: create live attach network" >&2; exit 1; }
    "$BIN" run -d --name lpeer --network livenet husk-rootless:local -- /netserver 18096 >/dev/null || { echo "FAIL: run live attach peer" >&2; exit 1; }
    wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/lpeer/state.json" || true
    lpeer_ip=$(sed -n 's/.*"ip":"\([^"]*\)".*/\1/p' "$HUSK_HOME/containers/lpeer/config.json")
    [ -n "$lpeer_ip" ] || { echo "FAIL: live attach peer has no IP" >&2; exit 1; }
    "$BIN" run -d --name lcli --network bridge husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: run live attach client" >&2; exit 1; }
    wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/lcli/state.json" || true
    "$BIN" network connect livenet lcli || { echo "FAIL: live network connect" >&2; exit 1; }
    "$BIN" exec lcli -- /hello read /proc/net/dev | grep -q 'eth2:' || { echo "FAIL: live connect did not add eth2" >&2; exit 1; }
    out=$("$BIN" exec lcli -- /netclient "$lpeer_ip" 18096 2>"$work/exec_err") || { echo "FAIL: live attach connectivity failed" >&2; cat "$work/exec_err" >&2; exit 1; }
    if [ "$out" != "pong" ]; then echo "FAIL: live attach expected pong, got: $out" >&2; exit 1; fi
    out=$("$BIN" exec lcli -- /dnsclient 127.0.0.11 lpeer A 2>"$work/exec_err") || { echo "FAIL: embedded DNS lookup after live connect failed" >&2; cat "$work/exec_err" >&2; exit 1; }
    if [ "$out" != "$lpeer_ip" ]; then echo "FAIL: live attach DNS expected $lpeer_ip, got: $out" >&2; exit 1; fi
    "$BIN" exec lcli -- /hello read /etc/hosts | grep -q 'lpeer' || { echo "FAIL: live attach hosts missing peer" >&2; exit 1; }
    if [ -e /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" = "0" ]; then
        "$BIN" run -d --name lpeer6 --network livenet husk-rootless:local -- /netserver -6 18097 >/dev/null || { echo "FAIL: run live attach IPv6 peer" >&2; exit 1; }
        wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/lpeer6/state.json" || true
        lpeer6_ip=$(sed -n 's/.*"ip6":"\([^"]*\)".*/\1/p' "$HUSK_HOME/containers/lpeer6/config.json")
        [ -n "$lpeer6_ip" ] || { echo "FAIL: live attach IPv6 peer has no address" >&2; exit 1; }
        if ! wait_until 100 0.05 "$BIN" exec lcli -- /netclient "$lpeer6_ip" 18097 >/dev/null 2>&1; then
            echo "FAIL: live attach IPv6 connectivity failed" >&2
            "$BIN" exec lcli -- /netclient "$lpeer6_ip" 18097 >"$work/exec_out" 2>"$work/exec_err" || true
            cat "$work/exec_out" "$work/exec_err" >&2
            exit 1
        fi
        "$BIN" stop lpeer6 >/dev/null; "$BIN" rm lpeer6 >/dev/null
    fi
    "$BIN" network disconnect livenet lcli || { echo "FAIL: live network disconnect" >&2; exit 1; }
    if "$BIN" exec lcli -- /hello read /proc/net/dev | grep -q 'eth2:'; then
        echo "FAIL: live disconnect left eth2 attached" >&2
        exit 1
    fi
    if timeout -k 1 2 "$BIN" exec lcli -- /netclient "$lpeer_ip" 18096 >/dev/null 2>&1; then
        echo "FAIL: disconnected network remained reachable" >&2
        exit 1
    fi
    "$BIN" network connect livenet lcli || { echo "FAIL: live network reconnect" >&2; exit 1; }
    "$BIN" stop lcli >/dev/null || { echo "FAIL: stop lcli before restart" >&2; exit 1; }
    "$BIN" start lcli >/dev/null || { echo "FAIL: start lcli with attachment" >&2; exit 1; }
    wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/lcli/state.json" || true
    out=$("$BIN" exec lcli -- /netclient "$lpeer_ip" 18096 2>"$work/exec_err") || { echo "FAIL: attachment not recreated on restart" >&2; cat "$work/exec_err" >&2; exit 1; }
    if [ "$out" != "pong" ]; then echo "FAIL: reattached network expected pong, got: $out" >&2; exit 1; fi
    "$BIN" network disconnect livenet lcli || { echo "FAIL: final disconnect" >&2; exit 1; }
    "$BIN" stop lcli >/dev/null; "$BIN" stop lpeer >/dev/null
    "$BIN" rm lcli >/dev/null; "$BIN" rm lpeer >/dev/null
    "$BIN" network rm livenet >/dev/null || { echo "FAIL: remove live attach network" >&2; exit 1; }
    step="rootless bridge port publishing + outbound ($net_helper)"
    "$work/ctx/netserver" 18092 >"$work/hostserver.log" 2>&1 &
    host_server=$!
    wait_until 100 0.02 "$work/ctx/netclient" 127.0.0.1 18092 || true
    "$BIN" run -d --name bsvc --network bridge --hostname nbox -p 127.0.0.1:18090:8080 husk-rootless:local -- /netserver 8080 >/dev/null || { echo "FAIL: run -d bridge service failed" >&2; exit 1; }
    wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/bsvc/state.json" || true
    if ! grep -q '"status":"running"' "$HUSK_HOME/containers/bsvc/state.json" 2>/dev/null; then
        echo "FAIL: bridge service did not reach running" >&2
        cat "$HUSK_HOME/containers/bsvc/state.json" >&2 || true
        cat "$HUSK_HOME/containers/bsvc/network.log" >&2 || true
        exit 1
    fi
    if ! wait_until 200 0.05 "$work/ctx/netclient" 127.0.0.1 18090; then
        echo "FAIL: published port 18090 is not reachable" >&2
        cat "$HUSK_HOME/containers/bsvc/network.log" >&2 || true
        exit 1
    fi
    out=$("$BIN" exec bsvc -- /netclient 10.0.2.2 18092 2>"$work/exec_err") || { echo "FAIL: outbound via gateway failed" >&2; cat "$work/exec_err" >&2; exit 1; }
    if [ "$out" != "pong" ]; then
        echo "FAIL: outbound expected pong, got: $out" >&2
        exit 1
    fi
    "$BIN" stop bsvc >/dev/null || { echo "FAIL: stop bsvc" >&2; exit 1; }
    if [ -e "$HUSK_HOME/containers/bsvc/network.pid" ] || [ -e "$HUSK_HOME/containers/bsvc/network.ready" ]; then
        echo "FAIL: bridge network helper state was not cleaned up" >&2
        exit 1
    fi
    "$BIN" rm bsvc >/dev/null || { echo "FAIL: rm bsvc" >&2; exit 1; }
    kill "$host_server" 2>/dev/null || true
    wait "$host_server" 2>/dev/null || true
    host_server=""
else
    set +e
    "$BIN" create --name badbridge --network bridge husk-rootless:local -- /hello >/dev/null 2>"$work/net_err"
    bridge_code=$?
    set -e
    if [ "$bridge_code" -eq 0 ]; then
        echo "FAIL: rootless --network bridge succeeded without pasta/slirp4netns" >&2
        exit 1
    fi
    if ! grep -q 'pasta\|slirp4netns' "$work/net_err"; then
        echo "FAIL: rootless bridge error lacks install hint: $(cat "$work/net_err")" >&2
        exit 1
    fi
    if [ -d "$HUSK_HOME/containers/badbridge" ]; then
        echo "FAIL: failed bridge create left a container dir" >&2
        exit 1
    fi
fi
set +e
"$BIN" run --network host -p 18080:80 husk-rootless:local -- /hello >/dev/null 2>"$work/net_err"
pub_code=$?
set -e
if [ "$pub_code" -eq 0 ]; then
    echo "FAIL: -p with host network unexpectedly succeeded" >&2
    exit 1
fi

step="rootless restart policies"
set +e
"$BIN" run --name rf --restart on-failure:2 husk-rootless:local -- /hello 7 >/dev/null 2>&1
rf_rc=$?
set -e
if [ "$rf_rc" -ne 7 ]; then echo "FAIL: rootless on-failure exit expected 7, got $rf_rc" >&2; exit 1; fi
if ! grep -q '"restart_count":2' "$HUSK_HOME/containers/rf/state.json" 2>/dev/null; then
    echo "FAIL: rootless on-failure restart count mismatch" >&2
    cat "$HUSK_HOME/containers/rf/state.json" >&2 || true
    exit 1
fi
"$BIN" rm rf >/dev/null
"$BIN" run -d --name ralways --restart always husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: run restart always" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/ralways/state.json" || true
"$BIN" stop ralways >/dev/null || { echo "FAIL: stop restart always" >&2; exit 1; }
if ! grep -q '"status":"exited"' "$HUSK_HOME/containers/ralways/state.json" 2>/dev/null; then
    echo "FAIL: rootless stop did not cancel restart policy" >&2
    cat "$HUSK_HOME/containers/ralways/state.json" >&2 || true
    exit 1
fi
sleep 0.3
if ! grep -q '"status":"exited"' "$HUSK_HOME/containers/ralways/state.json" 2>/dev/null; then
    echo "FAIL: rootless stopped container restarted" >&2
    exit 1
fi
"$BIN" rm ralways >/dev/null

step="rootless --rm auto-remove"
"$BIN" run --rm --name rmfg husk-rootless:local -- /hello >/dev/null || { echo "FAIL: rootless run --rm failed" >&2; exit 1; }
if [ -d "$HUSK_HOME/containers/rmfg" ]; then echo "FAIL: rootless --rm left container dir" >&2; exit 1; fi
"$BIN" run -d --rm --name rmd husk-rootless:local -- /hello >/dev/null || { echo "FAIL: rootless run -d --rm failed" >&2; exit 1; }
wait_until 200 0.05 test ! -d "$HUSK_HOME/containers/rmd" || true
if [ -d "$HUSK_HOME/containers/rmd" ]; then echo "FAIL: rootless detached --rm container not removed" >&2; exit 1; fi

step="rootless named volumes and bind mounts"
"$BIN" run --name mntwriter -v rvol:/data husk-rootless:local -- /hello write /data/msg volume-data >/dev/null || { echo "FAIL: volume write failed" >&2; exit 1; }
if [ "$(cat "$HUSK_HOME/volumes/rvol/msg" 2>/dev/null || true)" != "volume-data" ]; then
    echo "FAIL: named volume did not persist to host volume directory" >&2
    exit 1
fi
"$BIN" rm mntwriter >/dev/null
out=$("$BIN" run --name mntreader -v rvol:/data husk-rootless:local -- /hello read /data/msg) || { echo "FAIL: volume read failed" >&2; exit 1; }
if [ "$out" != "volume-data" ]; then echo "FAIL: volume read expected volume-data, got: $out" >&2; exit 1; fi
"$BIN" rm mntreader >/dev/null
"$BIN" volumes | grep -qx rvol || { echo "FAIL: husk volumes missing rvol" >&2; exit 1; }
"$BIN" volume inspect rvol | grep -q '"Name":"rvol"' || { echo "FAIL: volume inspect mismatch" >&2; exit 1; }
"$BIN" run -d --name mntheld -v rvol:/data husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: held container failed" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/mntheld/state.json" || true
set +e
"$BIN" volume rm rvol >/dev/null 2>"$work/vol_err"
vol_rc=$?
set -e
if [ "$vol_rc" -eq 0 ] || ! grep -q 'in use' "$work/vol_err"; then
    echo "FAIL: volume rm did not reject an in-use volume" >&2
    exit 1
fi
"$BIN" stop mntheld >/dev/null
"$BIN" rm mntheld >/dev/null
"$BIN" volume rm rvol >/dev/null || { echo "FAIL: volume rm failed" >&2; exit 1; }
"$BIN" volume create rovol >/dev/null || { echo "FAIL: volume create failed" >&2; exit 1; }
"$BIN" run --name roinit -v rovol:/data husk-rootless:local -- /hello write /data/msg ro >/dev/null || { echo "FAIL: ro volume seed failed" >&2; exit 1; }
"$BIN" rm roinit >/dev/null
out=$("$BIN" run --name roread -v rovol:/data:ro husk-rootless:local -- /hello read /data/msg) || { echo "FAIL: read-only volume read failed" >&2; exit 1; }
if [ "$out" != "ro" ]; then echo "FAIL: read-only volume output mismatch: $out" >&2; exit 1; fi
set +e
"$BIN" run --name rowrite -v rovol:/data:ro husk-rootless:local -- /hello write /data/no x >/dev/null 2>"$work/ro_err"
ro_rc=$?
set -e
if [ "$ro_rc" -eq 0 ] || ! grep -q 'Read-only file system' "$work/ro_err"; then
    echo "FAIL: write to read-only volume was not rejected" >&2
    cat "$work/ro_err" >&2 || true
    exit 1
fi
"$BIN" rm roread rowrite >/dev/null
"$BIN" volume rm rovol >/dev/null
"$BIN" volume create rootvol >/dev/null || { echo "FAIL: rootvol create failed" >&2; exit 1; }
"$BIN" run --name roroot --read-only --tmpfs /tmp -v rootvol:/data husk-rootless:local -- /hello write /data/msg yes >/dev/null || { echo "FAIL: read-only rootfs + volume write failed" >&2; exit 1; }
"$BIN" rm roroot >/dev/null
if [ "$(cat "$HUSK_HOME/volumes/rootvol/msg" 2>/dev/null || true)" != "yes" ]; then
    echo "FAIL: volume under --read-only rootfs did not persist" >&2
    exit 1
fi
"$BIN" volume rm rootvol >/dev/null
mkdir -p "$work/binddir"
chmod 777 "$work/binddir"
"$BIN" run --name bindwrite --network none -v "$work/binddir:/data:rw" husk-rootless:local -- /hello write /data/bfile bind-data >/dev/null || { echo "FAIL: bind mount write failed" >&2; exit 1; }
if [ "$(cat "$work/binddir/bfile" 2>/dev/null || true)" != "bind-data" ]; then echo "FAIL: bind mount did not write host file" >&2; exit 1; fi
out=$("$BIN" run --name bindread --network none -v "$work/binddir:/data:ro" husk-rootless:local -- /hello read /data/bfile) || { echo "FAIL: bind mount read failed" >&2; exit 1; }
if [ "$out" != "bind-data" ]; then echo "FAIL: bind mount read mismatch: $out" >&2; exit 1; fi
set +e
"$BIN" run --name bindro --network none -v "$work/binddir:/data:ro" husk-rootless:local -- /hello write /data/no x >/dev/null 2>"$work/bind_err"
bind_rc=$?
set -e
if [ "$bind_rc" -eq 0 ] || ! grep -q 'Read-only file system' "$work/bind_err"; then
    echo "FAIL: write to read-only bind mount was not rejected" >&2
    cat "$work/bind_err" >&2 || true
    exit 1
fi
"$BIN" rm bindwrite bindread bindro >/dev/null
printf 'file-data' > "$work/bindfile"
out=$("$BIN" run --name bindfile --network none -v "$work/bindfile:/data/file:ro" husk-rootless:local -- /hello read /data/file) || { echo "FAIL: bind file read failed" >&2; exit 1; }
if [ "$out" != "file-data" ]; then echo "FAIL: bind file read mismatch: $out" >&2; exit 1; fi
"$BIN" rm bindfile >/dev/null
"$BIN" run --name longmount --network none --mount type=volume,source=longvol,target=/data husk-rootless:local -- /hello write /data/msg long >/dev/null || { echo "FAIL: long --mount write failed" >&2; exit 1; }
"$BIN" rm longmount >/dev/null
if [ "$(cat "$HUSK_HOME/volumes/longvol/msg" 2>/dev/null || true)" != "long" ]; then echo "FAIL: --mount volume did not persist" >&2; exit 1; fi
"$BIN" volume rm longvol >/dev/null
set +e
"$BIN" create --name badmount -v vol:/data:bogus husk-rootless:local -- /hello >/dev/null 2>"$work/mount_err"
mount_rc=$?
set -e
if [ "$mount_rc" -eq 0 ] || [ -d "$HUSK_HOME/containers/badmount" ]; then
    echo "FAIL: invalid mount option was not rejected cleanly" >&2
    exit 1
fi

step="rootless hardening: caps + seccomp + read-only + tmpfs"
sec_out=$("$BIN" run --read-only --tmpfs /tmp --hostname sechost husk-rootless:local -- /hello security 2>"$work/sec_err") || { echo "FAIL: security run failed" >&2; cat "$work/sec_err" >&2; exit 1; }
for token in "capeff=0 capprm=0" "nnp=1" "seccomp=2" "unshare_errno=1" "userns_errno=1" "rotest_errno=30" "tmpwrite=1"; do
    case "$sec_out" in
        *"$token"*) ;;
        *) echo "FAIL: security output missing '$token': $sec_out" >&2; exit 1 ;;
    esac
done
set +e
"$BIN" create --name badlimit --memory 0 husk-rootless:local -- /hello >/dev/null 2>"$work/limit_err"
limit_code=$?
set -e
if [ "$limit_code" -eq 0 ]; then echo "FAIL: invalid rootless --memory unexpectedly succeeded" >&2; exit 1; fi
if [ -d "$HUSK_HOME/containers/badlimit" ]; then echo "FAIL: failed limit create left dir" >&2; exit 1; fi

step="rootless overlay + detached container"
"$BIN" run -d --name rsvc --hostname rbox husk-rootless:local -- /hello >/dev/null || { echo "FAIL: run -d failed" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"exited"' "$HUSK_HOME/containers/rsvc/state.json" || true
if ! grep -q '"status":"exited"' "$HUSK_HOME/containers/rsvc/state.json" 2>/dev/null; then
    echo "FAIL: detached rootless container did not exit" >&2
    cat "$HUSK_HOME/containers/rsvc/state.json" >&2 || true
    exit 1
fi
grep -q '"layout":"overlay"' "$HUSK_HOME/containers/rsvc/config.json" || { echo "FAIL: rootless layout is not overlay" >&2; cat "$HUSK_HOME/containers/rsvc/config.json" >&2; exit 1; }
"$BIN" logs rsvc | grep -q 'uid=1000 gid=1000' || { echo "FAIL: rootless logs uid/gid mismatch" >&2; "$BIN" logs rsvc >&2 || true; exit 1; }

step="rootless log rotation"
HUSK_LOG_MAX_BYTES=512 "$BIN" run -d --name rlog husk-rootless:local -- /hello spam >/dev/null || { echo "FAIL: rootless log rotation run" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"exited"' "$HUSK_HOME/containers/rlog/state.json" || true
[ -f "$HUSK_HOME/containers/rlog/output.log.1" ] || { echo "FAIL: log rotation did not create backup" >&2; ls -l "$HUSK_HOME/containers/rlog/" >&2 || true; exit 1; }
log_size=$(wc -c < "$HUSK_HOME/containers/rlog/output.log")
[ "$log_size" -le 512 ] || { echo "FAIL: rotated log exceeds limit ($log_size)" >&2; exit 1; }
"$BIN" logs rlog | grep -q 'spam line' || { echo "FAIL: rotated container logs unreadable" >&2; exit 1; }
"$BIN" rm rlog >/dev/null
"$BIN" run -d --name rlog2 --log-opt max-size=512 --log-opt max-file=2 husk-rootless:local -- /hello spam >/dev/null || { echo "FAIL: rootless log max-file run" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"exited"' "$HUSK_HOME/containers/rlog2/state.json" || true
[ -f "$HUSK_HOME/containers/rlog2/output.log.1" ] && [ -f "$HUSK_HOME/containers/rlog2/output.log.2" ] || { echo "FAIL: log max-file did not create .1/.2 backups" >&2; ls -l "$HUSK_HOME/containers/rlog2/" >&2 || true; exit 1; }
[ ! -f "$HUSK_HOME/containers/rlog2/output.log.3" ] || { echo "FAIL: log max-file created too many backups" >&2; exit 1; }
log2_size=$(wc -c < "$HUSK_HOME/containers/rlog2/output.log")
[ "$log2_size" -le 512 ] || { echo "FAIL: max-file log exceeds limit ($log2_size)" >&2; exit 1; }
"$BIN" logs prune --dry-run | grep -q 'rlog2/output.log.2' || { echo "FAIL: logs prune dry-run missed .2 backup" >&2; exit 1; }
"$BIN" logs prune >/dev/null || { echo "FAIL: logs prune" >&2; exit 1; }
[ ! -f "$HUSK_HOME/containers/rlog2/output.log.1" ] || { echo "FAIL: logs prune kept .1 backup" >&2; exit 1; }
"$BIN" rm rlog2 >/dev/null
"$BIN" run -d --name rnone --log-driver none husk-rootless:local -- /hello spam >/dev/null || { echo "FAIL: rootless log-driver none run" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"exited"' "$HUSK_HOME/containers/rnone/state.json" || true
if [ -s "$HUSK_HOME/containers/rnone/output.log" ]; then echo "FAIL: log-driver none wrote output.log" >&2; exit 1; fi
[ -z "$("$BIN" logs rnone)" ] || { echo "FAIL: log-driver none exposed logs" >&2; exit 1; }
"$BIN" rm rnone >/dev/null

step="rootless tty interactive"
if command -v script >/dev/null 2>&1; then
    out=$(printf 'rping\nq\n' | timeout -k 2 15 script -qec "$BIN run --rm -it --name rtty husk-rootless:local -- /hello stdin" /dev/null 2>&1) || { echo "FAIL: rootless run -it" >&2; echo "$out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'tty=1' || { echo "FAIL: rootless run -it isatty: $out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'got:rping' || { echo "FAIL: rootless run -it stdin: $out" >&2; exit 1; }
fi
"$BIN" run -d --name rttyexec husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: rootless run -d for tty exec" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/rttyexec/state.json" || true
if command -v script >/dev/null 2>&1; then
    out=$(printf 'rexec\nq\n' | timeout -k 2 15 script -qec "$BIN exec -it rttyexec -- /hello stdin" /dev/null 2>&1) || { echo "FAIL: rootless exec -it" >&2; echo "$out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'tty=1' || { echo "FAIL: rootless exec -it isatty: $out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'got:rexec' || { echo "FAIL: rootless exec -it stdin: $out" >&2; exit 1; }
fi
if command -v python3 >/dev/null 2>&1; then
    out=$(timeout -k 2 15 python3 tests/fixtures/pty_run.py 29 99 -- "$BIN" run --rm -it --name rttysize husk-rootless:local -- /hello size 2>&1) || { echo "FAIL: rootless run -it resize" >&2; echo "$out" >&2; exit 1; }
    printf '%s\n' "$out" | grep -q 'size=29x99 tty=1' || { echo "FAIL: rootless resize output: $out" >&2; exit 1; }
fi
"$BIN" stop rttyexec >/dev/null || { echo "FAIL: rootless stop rttyexec" >&2; exit 1; }
"$BIN" rm rttyexec >/dev/null || { echo "FAIL: rootless rm rttyexec" >&2; exit 1; }

step="rootless cgroup limits"
cg_parent="/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service"
if [ -d "$cg_parent" ] && [ -w "$cg_parent/cgroup.procs" ] && grep -q memory "$cg_parent/cgroup.controllers" 2>/dev/null; then
    "$BIN" run -d --name rcg --memory 64m --memory-swap 128m --cpus 0.5 --cpu-shares 512 --pids-limit 32 husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: rootless run with cgroup limits" >&2; exit 1; }
    wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/rcg/state.json" || true
    cg="$cg_parent/husk/rcg"
    [ "$(cat "$cg/memory.max" 2>/dev/null)" = "67108864" ] || { echo "FAIL: rootless memory.max mismatch" >&2; cat "$cg/memory.max" >&2 || true; exit 1; }
    [ "$(cat "$cg/cpu.max" 2>/dev/null)" = "50000 100000" ] || { echo "FAIL: rootless cpu.max mismatch" >&2; cat "$cg/cpu.max" >&2 || true; exit 1; }
    [ "$(cat "$cg/pids.max" 2>/dev/null)" = "32" ] || { echo "FAIL: rootless pids.max mismatch" >&2; cat "$cg/pids.max" >&2 || true; exit 1; }
    [ "$(cat "$cg/memory.swap.max" 2>/dev/null)" = "67108864" ] || { echo "FAIL: rootless memory.swap.max mismatch" >&2; cat "$cg/memory.swap.max" >&2 || true; exit 1; }
    grep -Eq '^[0-9]+$' "$cg/cpu.weight" || { echo "FAIL: rootless cpu.weight missing" >&2; cat "$cg/cpu.weight" >&2 || true; exit 1; }
    "$BIN" exec rcg -- /hello >/dev/null || { echo "FAIL: rootless exec in cgroup-limited container" >&2; exit 1; }
    "$BIN" stop rcg >/dev/null || { echo "FAIL: rootless stop cgroup container" >&2; exit 1; }
    "$BIN" rm rcg >/dev/null || { echo "FAIL: rootless rm cgroup container" >&2; exit 1; }
    [ ! -d "$cg" ] || { echo "FAIL: rootless cgroup was not cleaned up" >&2; exit 1; }
else
    echo "SKIP: rootless cgroup limits (no delegated user cgroup v2 hierarchy)" >&2
fi

step="rootless labels, networks, and health"
"$BIN" create --name rlab --label app=web --label env=native husk-rootless:local -- /hello >/dev/null || { echo "FAIL: rootless create labels" >&2; exit 1; }
"$BIN" inspect rlab | grep -q '"app":"web"' || { echo "FAIL: rootless labels inspect" >&2; exit 1; }
"$BIN" rm rlab >/dev/null
"$BIN" network create --label owner=native n1 >/dev/null || { echo "FAIL: rootless network create" >&2; exit 1; }
"$BIN" network ls | grep -q n1 || { echo "FAIL: rootless network ls" >&2; exit 1; }
"$BIN" network inspect n1 | grep -q '"owner":"native"' || { echo "FAIL: rootless network inspect" >&2; exit 1; }
"$BIN" network rm n1 >/dev/null || { echo "FAIL: rootless network rm" >&2; exit 1; }
"$BIN" run -d --name rhealth --health-cmd /hello --health-interval 100ms --health-timeout 1s --health-retries 2 husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: rootless health run" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"healthy"' "$HUSK_HOME/containers/rhealth/health.json" || true
grep -q '"status":"healthy"' "$HUSK_HOME/containers/rhealth/health.json" 2>/dev/null || { echo "FAIL: rootless health did not become healthy" >&2; cat "$HUSK_HOME/containers/rhealth/health.json" >&2 || true; exit 1; }
"$BIN" stop rhealth >/dev/null; "$BIN" rm rhealth >/dev/null
"$BIN" run -d --name rhealth --health-cmd "/hello 7" --health-interval 100ms --health-timeout 1s --health-retries 2 husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: rootless unhealthy run" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"unhealthy"' "$HUSK_HOME/containers/rhealth/health.json" || true
grep -q '"status":"unhealthy"' "$HUSK_HOME/containers/rhealth/health.json" 2>/dev/null || { echo "FAIL: rootless health did not become unhealthy" >&2; cat "$HUSK_HOME/containers/rhealth/health.json" >&2 || true; exit 1; }
"$BIN" stop rhealth >/dev/null; "$BIN" rm rhealth >/dev/null

step="rootless custom network switching and isolation"
if [ -n "$("$BIN" network ls 2>/dev/null)" ]; then
    if [ -n "$net_helper" ]; then
        "$BIN" network create rnet >/dev/null || { echo "FAIL: rootless custom network create" >&2; exit 1; }
        "$BIN" run -d --name rnet1 --network rnet husk-rootless:local -- /netserver 8080 >/dev/null || { echo "FAIL: rootless custom network run" >&2; exit 1; }
        wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/rnet1/state.json" || true
        grep -q '"status":"running"' "$HUSK_HOME/containers/rnet1/state.json" 2>/dev/null || { echo "FAIL: rootless custom network container did not start" >&2; cat "$HUSK_HOME/containers/rnet1/state.json" >&2; cat "$HUSK_HOME/containers/rnet1/output.log" >&2 || true; exit 1; }
        grep -q '"network_subnet":"10.89.0.0/24"' "$HUSK_HOME/containers/rnet1/config.json" || { echo "FAIL: rootless custom network subnet missing" >&2; cat "$HUSK_HOME/containers/rnet1/config.json" >&2; exit 1; }
        ip1=$(python3 -c "import json;print(json.load(open('$HUSK_HOME/containers/rnet1/config.json'))['ip'])" 2>/dev/null || true)
        case "$ip1" in
            10.89.0.*) ;;
            *) echo "FAIL: rootless custom network IP missing: $ip1" >&2; exit 1 ;;
        esac
        pid=$(python3 -c "import json;print(json.load(open('$HUSK_HOME/containers/rnet1/state.json'))['pid'])" 2>/dev/null || true)
        if [ -n "$pid" ]; then
            grep -q "$ip1" "/proc/$pid/net/fib_trie" 2>/dev/null || { echo "FAIL: rootless custom network address not configured in netns" >&2; cat "/proc/$pid/net/fib_trie" >&2 | head -20; exit 1; }
        fi
        helper_pid=$(cat "$HUSK_HOME/containers/rnet1/network.pid" 2>/dev/null || true)
        if [ -n "$helper_pid" ] && [ -r "/proc/$helper_pid/cmdline" ]; then
            cmdline=$(tr '\0' ' ' < "/proc/$helper_pid/cmdline")
            case "$cmdline" in
                *10.0.2.100*|*--cidr=10.0.2.0/24*) ;;
                *) echo "FAIL: rootless helper not configured for shared-network outbound: $cmdline" >&2; exit 1 ;;
            esac
        fi
        "$BIN" run -d --name rnet2 --network rnet husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: rootless custom network second container run" >&2; exit 1; }
        wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/rnet2/state.json" || true
        grep -q '"status":"running"' "$HUSK_HOME/containers/rnet2/state.json" 2>/dev/null || { echo "FAIL: rootless custom network second container did not start" >&2; cat "$HUSK_HOME/containers/rnet2/state.json" >&2; cat "$HUSK_HOME/containers/rnet2/output.log" >&2 || true; exit 1; }
        ip2=$(python3 -c "import json;print(json.load(open('$HUSK_HOME/containers/rnet2/config.json'))['ip'])" 2>/dev/null || true)
        [ "$ip1" != "$ip2" ] || { echo "FAIL: rootless custom network containers share an IP" >&2; exit 1; }
        out=$("$BIN" exec rnet2 -- /netclient "$ip1" 8080 2>"$work/exec_err") || { status=$?; echo "FAIL: rootless container-to-container switch failed ($status)" >&2; cat "$work/exec_err" >&2; cat "/proc/$pid/net/fib_trie" >&2 | head -30 || true; exit 1; }
        [ "$out" = "pong" ] || { echo "FAIL: rootless container-to-container response mismatch: $out" >&2; exit 1; }
        "$BIN" stop rnet1 >/dev/null; "$BIN" stop rnet2 >/dev/null
        "$BIN" rm rnet1 >/dev/null; "$BIN" rm rnet2 >/dev/null
        "$BIN" network rm rnet >/dev/null || { echo "FAIL: rootless custom network rm" >&2; exit 1; }
    fi
fi

step="rootless attach to exited container"step="rootless attach to exited container"
"$BIN" attach rsvc | grep -q 'uid=1000 gid=1000' || { echo "FAIL: attach output mismatch" >&2; exit 1; }
"$BIN" rm rsvc >/dev/null

step="rootless exec into running container"
"$BIN" run -d --name rexec --hostname rbox -e HUSK_TEST=exec husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: run -d sleeper failed" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/rexec/state.json" || true
if ! grep -q '"status":"running"' "$HUSK_HOME/containers/rexec/state.json" 2>/dev/null; then
    echo "FAIL: rootless sleeper did not reach running" >&2
    cat "$HUSK_HOME/containers/rexec/state.json" >&2 || true
    exit 1
fi
out=$("$BIN" exec rexec -- /hello 2>"$work/exec_err") || { status=$?; echo "FAIL: exec failed ($status)" >&2; cat "$work/exec_err" >&2; exit 1; }
case "$out" in
    *"uid=1000 gid=1000 host=rbox"*"msg=exec"*) ;;
    *) echo "FAIL: exec output mismatch: $out" >&2; exit 1 ;;
esac
set +e
"$BIN" exec rexec /hello 7 >/dev/null 2>"$work/exec_err"
code=$?
set -e
if [ "$code" -ne 7 ]; then
    echo "FAIL: exec exit status 7 not propagated (got $code)" >&2
    cat "$work/exec_err" >&2 || true
    exit 1
fi
"$BIN" stop rexec >/dev/null
wait_until 200 0.05 grep -q '"status":"exited"' "$HUSK_HOME/containers/rexec/state.json" || true
"$BIN" rm rexec >/dev/null

step="concurrent lifecycle operations"
"$BIN" create --name rconc husk-rootless:local -- /hello sleep >/dev/null || { echo "FAIL: concurrent create" >&2; exit 1; }
("$BIN" start rconc >"$work/conc_start1.out" 2>&1; echo $? >"$work/conc_start1.rc") &
p1=$!
("$BIN" start rconc >"$work/conc_start2.out" 2>&1; echo $? >"$work/conc_start2.rc") &
p2=$!
wait "$p1" "$p2" || true
ok_starts=0
for i in 1 2; do
    rc=$(cat "$work/conc_start$i.rc" 2>/dev/null || echo 99)
    if [ "$rc" -eq 0 ]; then ok_starts=$((ok_starts + 1)); fi
done
if [ "$ok_starts" -ne 1 ]; then
    echo "FAIL: concurrent start expected exactly one winner, got $ok_starts" >&2
    cat "$work"/conc_start*.out "$work"/conc_start*.rc >&2 || true
    exit 1
fi
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/rconc/state.json" || true
grep -q '"status":"running"' "$HUSK_HOME/containers/rconc/state.json" 2>/dev/null || { echo "FAIL: concurrent start container not running" >&2; cat "$HUSK_HOME/containers/rconc/state.json" >&2 || true; exit 1; }
for n in 1 2 3 4; do
    case "$n" in
        1) ("$BIN" exec rconc -- /hello >"$work/conc_exec1.out" 2>"$work/conc_exec1.err"; echo $? >"$work/conc_exec1.rc") & ep1=$! ;;
        2) ("$BIN" exec rconc -- /hello >"$work/conc_exec2.out" 2>"$work/conc_exec2.err"; echo $? >"$work/conc_exec2.rc") & ep2=$! ;;
        3) ("$BIN" exec rconc -- /hello >"$work/conc_exec3.out" 2>"$work/conc_exec3.err"; echo $? >"$work/conc_exec3.rc") & ep3=$! ;;
        4) ("$BIN" exec rconc -- /hello >"$work/conc_exec4.out" 2>"$work/conc_exec4.err"; echo $? >"$work/conc_exec4.rc") & ep4=$! ;;
    esac
done
wait "$ep1" "$ep2" "$ep3" "$ep4" || true
for i in 1 2 3 4; do
    if [ "$(cat "$work/conc_exec$i.rc")" -ne 0 ] || ! grep -q 'uid=1000' "$work/conc_exec$i.out"; then
        echo "FAIL: concurrent exec $i failed" >&2
        cat "$work/conc_exec$i.out" "$work/conc_exec$i.err" >&2 || true
        exit 1
    fi
done
("$BIN" stop rconc >"$work/conc_stop1.out" 2>&1; echo $? >"$work/conc_stop1.rc") &
s1=$!
("$BIN" stop rconc >"$work/conc_stop2.out" 2>&1; echo $? >"$work/conc_stop2.rc") &
s2=$!
wait "$s1" "$s2" || true
for i in 1 2; do
    if [ "$(cat "$work/conc_stop$i.rc")" -ne 0 ]; then
        echo "FAIL: concurrent stop $i failed" >&2
        cat "$work/conc_stop$i.out" >&2 || true
        exit 1
    fi
done
grep -q '"status":"exited"' "$HUSK_HOME/containers/rconc/state.json" 2>/dev/null || { echo "FAIL: concurrent stop did not exit" >&2; exit 1; }
"$BIN" rm rconc >/dev/null || { echo "FAIL: concurrent lifecycle rm" >&2; exit 1; }
echo "ok: husk rootless integration passed"
