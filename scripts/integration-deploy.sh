#!/bin/sh
# Integration smoke test for native deploy/rolling updates and the built-in
# reverse proxy (plain HTTP, TLS 1.3, admin dashboard). Runs rootless as an
# ordinary user; needs the same rootless prerequisites as integration-rootless.sh.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
resolve_bin "$@"
if [ "$(id -u)" -eq 0 ]; then
    echo "run this script as an ordinary user, not root" >&2
    exit 2
fi
if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP: python3 is required for proxy/deploy integration checks" >&2
    exit 77
fi

CC=$(find_cc) || { echo "no clang found: set CC or BLOOD_CC" >&2; exit 2; }

mkdir -p target
work=$(mktemp -d "$PWD/target/husk-deploy.XXXXXX")
proxy_pid=""
http_port=""
cleanup() {
    status=$?
    if [ -n "$http_port" ]; then
        pkill -TERM -f "proxy --listen 127.0.0.1:$http_port" 2>/dev/null || true
        pkill -KILL -f "proxy --listen 127.0.0.1:$http_port" 2>/dev/null || true
    fi
    if [ -n "$proxy_pid" ]; then kill -TERM -- "-$proxy_pid" 2>/dev/null || true; kill -9 -- "-$proxy_pid" 2>/dev/null || true; fi
    if [ -x "$BIN" ] && [ -n "${HUSK_HOME:-}" ]; then
        for c in pbackend; do "$BIN" stop "$c" >/dev/null 2>&1 || true; "$BIN" rm -f "$c" >/dev/null 2>&1 || true; done
        "$BIN" deploy rm shop >/dev/null 2>&1 || true
    fi
    if [ "$status" -ne 0 ]; then echo "FAIL: deploy integration exited $status during: $step" >&2; fi
    rm -rf "$work"
}
trap cleanup EXIT
step="setup"

mkdir -p "$work/ctx/bin"
"$CC" -O2 -static tests/fixtures/hello.c -o "$work/ctx/hello"
"$CC" -O2 -static tests/fixtures/netserver.c -o "$work/ctx/netserver"
"$CC" -O2 -static tests/fixtures/sh.c -o "$work/ctx/bin/sh"
printf 'FROM scratch\nCOPY hello /hello\nCOPY netserver /netserver\nCOPY bin/sh /bin/sh\nUSER 1000:1000\n' > "$work/ctx/Dockerfile"
export BPACK_STORE="$work/store"
export HUSK_HOME="$work/home"
"$BIN" build -t deploy:local "$work/ctx" >/dev/null 2>&1 || { echo "FAIL: image build failed" >&2; exit 1; }

step="deploy rolling update"
cat > "$work/service.json" <<JSON
{
  "name": "shop",
  "services": [
    {
      "name": "api",
      "image": "deploy:local",
      "command": ["/hello", "sleep"],
      "env": ["VERSION=v1"],
      "labels": {"tier": "backend"},
      "health_cmd": ["/hello"],
      "health_interval_ms": 100,
      "health_timeout_ms": 1000,
      "health_retries": 2,
      "proxy_host": "api.local",
      "proxy_target": "127.0.0.1:1"
    }
  ]
}
JSON
"$BIN" deploy apply -f "$work/service.json" >/dev/null || { echo "FAIL: deploy apply v1" >&2; exit 1; }
[ -d "$HUSK_HOME/containers/shop-api-r1-0" ] || { echo "FAIL: deploy v1 container missing" >&2; exit 1; }
grep -q '"status":"healthy"' "$HUSK_HOME/containers/shop-api-r1-0/health.json" || { echo "FAIL: deploy v1 not healthy" >&2; exit 1; }
"$BIN" deploy status shop | grep -q '"revision":1' || { echo "FAIL: deploy status v1" >&2; exit 1; }
"$BIN" deploy list | grep -q '^shop' || { echo "FAIL: deploy list" >&2; exit 1; }
python3 - "$work/service.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['services'][0]['env']=['VERSION=v2']
json.dump(d,open(p,'w'))
PY
"$BIN" deploy apply -f "$work/service.json" >/dev/null || { echo "FAIL: deploy apply v2" >&2; exit 1; }
[ -d "$HUSK_HOME/containers/shop-api-r2-0" ] || { echo "FAIL: deploy v2 container missing" >&2; exit 1; }
[ ! -d "$HUSK_HOME/containers/shop-api-r1-0" ] || { echo "FAIL: old deploy container not retired" >&2; exit 1; }
grep -q 'VERSION=v2' "$HUSK_HOME/containers/shop-api-r2-0/config.json" || { echo "FAIL: deploy v2 env missing" >&2; exit 1; }
python3 - "$work/service.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['services'][0]['health_cmd']=['/hello','7']; d['services'][0]['env']=['VERSION=bad']
json.dump(d,open(p,'w'))
PY
if "$BIN" deploy apply -f "$work/service.json" >/dev/null 2>&1; then echo "FAIL: unhealthy deploy succeeded" >&2; exit 1; fi
grep -q '"status":"running"' "$HUSK_HOME/containers/shop-api-r2-0/state.json" 2>/dev/null || { echo "FAIL: failed rollout retired healthy version" >&2; exit 1; }
[ ! -d "$HUSK_HOME/containers/shop-api-r3-0" ] || { echo "FAIL: failed rollout left bad container" >&2; exit 1; }
"$BIN" deploy rm shop >/dev/null || { echo "FAIL: deploy rm" >&2; exit 1; }
[ ! -d "$HUSK_HOME/containers/shop-api-r2-0" ] || { echo "FAIL: deploy rm left container" >&2; exit 1; }

step="proxy plain HTTP, dashboard, and TLS"
base_port=$((22000 + ($$ % 10000)))
backend_port=$base_port
http_port=$((base_port + 1))
https_port=$((base_port + 2))
"$BIN" run -d --name pbackend --network host --label husk.proxy.host=api.local \
    --label "husk.proxy.target=127.0.0.1:$backend_port" deploy:local /netserver "$backend_port" --http >/dev/null || { echo "FAIL: proxy backend start" >&2; exit 1; }
wait_until 200 0.05 grep -q '"status":"running"' "$HUSK_HOME/containers/pbackend/state.json" || true
sleep 0.2
tls_args=""
if command -v openssl >/dev/null 2>&1; then
    mkdir -p "$work/tls"
    if openssl ecparam -name prime256v1 -genkey -noout -out "$work/tls/ca.key" >/dev/null 2>&1 &&
       openssl req -x509 -new -key "$work/tls/ca.key" -sha256 -days 2 -subj "/CN=husk-test-ca" \
           -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
           -addext "subjectKeyIdentifier=hash" -out "$work/tls/ca.crt" >/dev/null 2>&1 &&
       openssl ecparam -name prime256v1 -genkey -noout -out "$work/tls/server.key" >/dev/null 2>&1 &&
       openssl req -new -key "$work/tls/server.key" -subj "/CN=localhost" -out "$work/tls/server.csr" >/dev/null 2>&1; then
        cat > "$work/tls/ext.cnf" <<'CNF'
subjectAltName=DNS:localhost,IP:127.0.0.1
authorityKeyIdentifier=keyid,issuer
subjectKeyIdentifier=hash
basicConstraints=CA:FALSE
keyUsage=digitalSignature
extendedKeyUsage=serverAuth
CNF
        if openssl x509 -req -in "$work/tls/server.csr" -CA "$work/tls/ca.crt" -CAkey "$work/tls/ca.key" \
            -CAcreateserial -out "$work/tls/server.crt" -days 2 -sha256 -extfile "$work/tls/ext.cnf" >/dev/null 2>&1; then
            tls_args="--tls-listen 127.0.0.1:$https_port --cert $work/tls/server.crt --key $work/tls/server.key --tls-host localhost"
        fi
    fi
fi
"$BIN" proxy --listen "127.0.0.1:$http_port" $tls_args >"$work/proxy.log" 2>&1 &
proxy_pid=$!
sleep 0.4
python3 - "$http_port" "$https_port" "$work/tls/ca.crt" "$tls_args" <<'PY'
import socket, sys, ssl
http_port = int(sys.argv[1]); https_port = int(sys.argv[2])
cafile = sys.argv[3]; tls_args = sys.argv[4]
def http(port, path, host, ctx=None):
    s = socket.create_connection(("127.0.0.1", port), 3)
    if ctx:
        s = ctx.wrap_socket(s, server_hostname="localhost")
    s.sendall(f"GET {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n".encode())
    out = b""
    while True:
        d = s.recv(4096)
        if not d: break
        out += d
    s.close()
    return out.decode(errors="replace")
r = http(http_port, "/", "api.local")
assert "200 OK" in r and "pong" in r, r
assert http(http_port, "/large", "api.local").partition("\r\n\r\n")[2] == "a" * 262144
r = http(http_port, "/", "missing.local")
assert "502 Bad Gateway" in r, r
r = http(http_port, "/_husk", "admin.local")
assert "200 OK" in r and "husk dashboard" in r and "pbackend" in r and "api.local" in r, r[:300]
if tls_args:
    ctx = ssl.create_default_context(cafile=cafile)
    text = http(https_port, "/", "api.local", ctx)
    assert "200 OK" in text and "pong" in text, text
    assert http(https_port, "/large", "api.local", ctx).partition("\r\n\r\n")[2] == "a" * 262144
PY
echo "ok: husk deploy/proxy integration passed"
