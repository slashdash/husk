<p align="center"><img src="assets/husk-logo-640.png" alt="husk logo" width="360"></p>

# husk

A container runtime and supporting tooling written in [Blood](https://github.com/anomalyco/blood).

`husk` runs standard OCI/Docker images without Docker, containerd, runc, or a
daemon on the host. Image pulling, OCI layout, layer verification/unpacking, and
Dockerfile builds reuse [`anomalyco/bpack`](https://github.com/anomalyco/bpack); the
container launcher, Linux namespaces, overlay rootfs, PID 1 init, container
lifecycle, and runtime tooling live in `lib/runtime` and `apps/husk`.

## Status

Milestone 8: deploy layer — container labels and healthchecks, Docker networks
API, stock Docker Compose compatibility, rolling native `deploy` apps, and a
built-in HTTP/TLS reverse proxy with an admin dashboard — on top of interactive
TTY/pty support, rootless cgroup v2 delegation, the daemon lifecycle/restart
policies/events/systemd user service, persistent storage (bind mounts and named
volumes including read-only mounts), Docker CLI `exec`, legacy `/build`, and
`--rm` auto-remove, and isolation hardening (capability bounding-set drop,
default seccomp deny list, read-only rootfs/tmpfs, cgroup v2 limits), rootful
bridge networking with port publishing, rootless `pasta`/`slirp4netns` bridge
networking, rootless `host`/`none` modes, rtnetlink setup in Blood, rootless
user/group mapping, `exec` into running containers via `setns`, `attach` output
following, overlay rootfs, PID 1 init, and container lifecycle.

```sh
# Pulls alpine:3.22 on demand, unpacks layers into the shared cache, and runs
# /bin/sh inside an overlay rootfs with a Blood PID 1 init.
husk run alpine:3.22 -- /bin/sh -c 'echo hello; hostname; ls /'

# Named/detached containers and lifecycle commands.
husk create --name svc -e MODE=prod myapp:latest -- /app/server
husk start svc
husk run -d --name web --network bridge -p 8080:80/tcp -v webdata:/data nginx:alpine
husk run --read-only --tmpfs /tmp -v /host/config:/etc/app:ro --memory 256m --cpus 1 --pids-limit 128 app:latest
husk volume create data
husk volume ls
husk volume inspect data
husk volume rm data
husk ps
husk logs -f svc
husk exec svc -- /bin/sh -c 'echo inside'
husk attach svc
husk stop svc
husk inspect svc
husk rm svc

# Labels, healthchecks, Docker networks, and interactive TTY.
husk run -d --name svc --label app=web --health-cmd /hello --health-interval 10s site:local
husk network create --label owner=team appnet
husk deploy apply -f stack.json          # rolling, health-gated update
husk deploy status shop
husk proxy --listen 0.0.0.0:8080 --tls-listen 0.0.0.0:8443 --cert cert.pem --key key.pem --tls-host example.com
curl http://127.0.0.1:8080/_husk      # admin dashboard

# Build an image from a Dockerfile without Docker or BuildKit.
husk build -t site:local .

# Image commands delegate to the vendored bpack engine.
husk images
husk inspect site:local
husk tag site:local preview:local
husk rmi preview:local
husk prune --dry-run
husk network cleanup        # rootful: remove bridge husk0 + base NAT/forward rules
husk daemon                  # Docker Engine API-compatible daemon on a unix socket
```

Run/create options:

- `--name NAME` persistent container name (otherwise a unique ID is generated)
- `-d` / `--detach` run in the background with logs captured
- `-i` / `--interactive` keep stdin open (for daemon/API attached containers and `run -i`)
- `-t` / `--tty` allocate a pseudoterminal (combine as `-it`); supports stdin/stdout/stderr streaming, raw host terminal mode, and window-size propagation
- `--keep` keep an unnamed container's files after a foreground run exits
- `--rm` remove the container automatically after it exits (also honors Docker `HostConfig.AutoRemove`; conflicts with `--restart`)
- `--log-driver json-file|local|none` (default `json-file`): `json-file`/`local` capture detached non-TTY logs and rotate to `output.log` + backups; `none` discards detached output and leaves logs empty
- `--log-opt max-size=SIZE` / `--log-opt max-file=N` (N 1..1000, default 1) configure rotation size/count; `HUSK_LOG_MAX_BYTES` (accepts byte suffixes like `512k`, `0` disables) remains the env fallback for `max-size`
- `--restart POLICY` restart policy: `no`, `on-failure`, `on-failure:N`, `always`, or `unless-stopped` (also honors Docker `HostConfig.RestartPolicy`)
- `--pull` resolve the reference from the registry even when it exists locally
- `--authfile FILE` registry credentials (defaults to `REGISTRY_AUTH_FILE`)
- `-e KEY=VALUE` / `-e KEY` set or inherit an environment variable
- `-w DIR` / `--workdir DIR` working directory override
- `--hostname NAME` UTS hostname (default `husk`)
- `--network none|host|bridge` network mode. Rootful defaults to `bridge`;
  rootless defaults to `none` and also accepts `host` and `bridge` (the latter
  uses `pasta` if installed, falling back to `slirp4netns`).
- `-p [HOST_IP:]HOST:CONTAINER[/tcp|udp]` publish a port on the host, optionally bound to an IPv4 address (or an IPv6 address in brackets, `[::1]:8080:80`, with rootless `pasta`; requires `--network bridge`)
- `-v SOURCE:TARGET[:ro]` bind mount or named volume (repeatable). `SOURCE` starting with `/`, `.`, or containing `/` is a host bind path; otherwise it is a named volume under `$HUSK_HOME/volumes/SOURCE`.
- `--mount type=bind|volume,source=SRC,target=DST[,readonly]` long mount syntax (aliases `src`, `dst`, `destination`, `readonly` bare or boolean; repeatable)
- `--read-only` remount the container root filesystem read-only (mounted volumes/bind mounts stay writable unless marked read-only themselves)
- `-v /data` creates an anonymous volume; image `VOLUME` declarations are materialized as per-container anonymous volumes (cleaned up with the container on `rm`/`--rm`) and named volumes can be mounted with `-v NAME:/data`
- `--tmpfs DIR` mount a fresh tmpfs at an absolute path (repeatable)
- `--memory SIZE` / `--memory-swap SIZE|-1` / `--cpus N` / `--cpu-shares N` / `--cpuset-cpus LIST` / `--cpuset-mems LIST` / `--pids-limit N` / `--blkio-weight N` cgroup v2 limits (rootful, or rootless via the systemd user delegated cgroup v2 hierarchy; unsupported controllers fail clearly)
- `--security-opt seccomp=unconfined` disables seccomp, `seccomp=default` keeps the built-in deny list, and `seccomp=FILE` (or inline JSON) loads a bounded Docker-style seccomp profile (`defaultAction`/`syscalls` with `SCMP_ACT_ALLOW`/`ERRNO`/`KILL`/`TRAP`/`LOG`/`TRACE`, optional `errnoRet`) compiled to an x86-64 BPF filter
- `-l KEY=VALUE` / `--label KEY=VALUE` attach container labels (repeatable; visible in inspect, list, filters, and events)
- `--health-cmd CMD` / `--health-interval DUR` / `--health-timeout DUR` / `--health-retries N` / `--health-start-period DUR` run a health command inside the container and track `starting`/`healthy`/`unhealthy` state (durations like `100ms`, `30s`, `2m`; Docker API `Healthcheck` with `CMD`/`CMD-SHELL`/`NONE` is also supported)

Lifecycle commands:

- `start [-a|--attach] NAME...`
- `stop [-t SECONDS] NAME...` (SIGTERM, then SIGKILL after the grace period)
- `restart [-t SECONDS] NAME...` (stop then start in the background)
- `pause NAME...` / `unpause NAME...` freeze/resume every process in the container PID namespace (SIGSTOP/SIGCONT); stopping a paused container resumes it first
- `rename OLD NEW` rename a container (running containers are redirected through a hidden alias until stopped/removed)
- `stats [NAME...]` and `top NAME` host-side CPU/memory/PID/process views
- `kill [-s SIGNAL] NAME...` (default SIGKILL)
- `rm [-f] NAME...`
- `ps [-a]`
- `logs [-f] NAME`, `logs prune [--dry-run]` (remove all rotated `output.log.N` backups)
- `exec [-i] [-t] [-e KEY[=VALUE]] [-w DIR] NAME [--] COMMAND...` join a running container's namespaces via `setns` and run a command with its env/cwd/user; `-t` attaches a pty, `-i` forwards stdin
- `attach NAME` follow container output until exit and return its exit status (no interactive stdin for detached containers; use foreground `run`, `start -a`, or `exec` for terminal I/O)
- `inspect NAME` (container first, then image)
- `events [--filter key=value]... [--since TIME] [--until TIME] [-f|--follow]` print matching JSON event lines from `events.jsonl` (filters: `type`, `event`/`action`, `container`, `image`, `volume`, `label`; times accept Unix/RFC3339/relative durations)
- `push [--authfile FILE] IMAGE [TARGET]` upload a local image/tag to its registry (or TARGET) via vendored bpack; credentials default to `REGISTRY_AUTH_FILE` or Docker `config.json`
- `pull IMAGE` pull an image/tag into the local store (large blobs stream through bounded ranged GETs when the registry honors `Range`, falling back to a bounded full read)
- `login [-u USERNAME] [-p PASSWORD|--password-stdin] [SERVER]` / `logout [SERVER]` manage base64 credentials in `REGISTRY_AUTH_FILE` (default `$DOCKER_CONFIG/config.json` or `~/.docker/config.json`); `search [--limit N] TERM` queries Docker Hub
- `save [-o FILE] IMAGE...` / `load [-i FILE]` write/read Docker `manifest.json` tar archives (`-o -`/omitted `-i` use stdio)
- `cp CONTAINER:PATH HOST_PATH` / `cp HOST_PATH CONTAINER:PATH` copy files/directories in or out of a container rootfs
- `diff CONTAINER` list added/changed/deleted paths relative to the image root
- `commit [-m MESSAGE] [-a AUTHOR] CONTAINER [REPO[:TAG]]` commit the container filesystem into a local image
- `export [-o FILE] CONTAINER` / `import [-c CMD] [-e KEY[=VALUE]] FILE [REPO[:TAG]]` write/read a container rootfs tar (Docker `export`/`import` flow)
- `volume create NAME`, `volume ls` (`volumes`), `volume inspect NAME`, `volume rm NAME...` named volume management
- `network create [--driver DRIVER] [--subnet CIDR] [--gateway IP] [--label K=V] NAME`, `network ls`, `network inspect NAME`, `network rm NAME...`, `network connect NETWORK CONTAINER`, `network disconnect NETWORK CONTAINER` manage named networks (also exposed through Docker `/networks` API; custom networks use the bridge data plane and appear in container `NetworkSettings`; connecting/disconnecting a running container reconfigures its netns live for rootful and rootless bridge containers)
- Bridge containers receive a host-managed bind-mounted `/etc/hosts` containing peer container names and hostnames on the same network (resynced on create/start/stop/rm and network connect/disconnect) **and** an embedded container DNS proxy on `127.0.0.11:53`; it resolves names from the live hosts file (IPv4 and IPv6) and forwards other queries to the helper DNS (rootless) or non-loopback host resolvers (rootful; override with `HUSK_DNS_UPSTREAM=addr[,addr]`)
- `network cleanup` rootful: refuses if a bridge container is running; otherwise cleans per-container bridge leftovers and removes `husk0` plus the base `MASQUERADE`/`FORWARD` rules. On the `nf_tables` backend, bridge/port rule mutation uses in-Blood netlink batches (`ip husk` table); `network nft-selftest` verifies table/rule CRUD in a fresh user+network namespace
- `deploy apply -f FILE`: apply a JSON app spec (services with image, command, env, labels, ports, network, replicas, healthcheck, `proxy_host`, `proxy_target`); new health-gated replicas replace old containers only after becoming healthy, failed rollouts keep the previous containers, and state is saved under `$HUSK_HOME/apps/<name>.json`
- `deploy status [APP]`, `deploy list`, `deploy rm APP`: inspect or remove native deployed apps
- `proxy --listen ADDR [--tls-listen ADDR --cert FILE --key FILE --tls-host NAME]`: reverse proxy routing by `Host` to running, healthy containers labeled `husk.proxy.host` with `husk.proxy.target` (or their published host port); supports plain HTTP, TLS 1.3 via vendored `pkg/tls`, round-robin across matching containers, and `/_husk` HTML dashboard
- `daemon [--socket PATH]`: Docker Engine API-compatible daemon (default `$HUSK_HOME/husk.sock`; supports systemd socket activation)
- `scripts/install-systemd-user.sh [BIN]`: install/enable the systemd user service and socket

Environment:

- `BPACK_STORE` image store (default `$XDG_DATA_HOME/bpack/images`), shared with bpack
- `HUSK_HOME` container state (default `$XDG_DATA_HOME/husk`)
- `HUSK_ROOTFS=extract` force extracted rootfs (skip overlayfs)
- `REGISTRY_AUTH_FILE` containers `auth.json` / Docker `config.json`

## Layout

```
workspace.blood
assets/             logo and icon branding
apps/husk/          CLI + container model/lifecycle/supervisor, daemon, networks, health, deploy, proxy
lib/runtime/        Linux syscall bindings, launcher, PID 1 init, overlay probe
lib/bpack/          vendored image engine (bpack) + prepare_run bridge
lib/oci/            vendored OCI image helpers
pkg/                vendored Blood packages needed by bpack (v0.0.25)
config/apparmor/    userns AppArmor profile template for rootless runs
scripts/            static build, userns profile installer, integration tests
tests/fixtures/     static payload and TCP echo server used by integration tests
```

Vendored `lib/oci` and `lib/bpack` come from `anomalyco/bpack` (MIT, see
`LICENSE.bpack`), with local additions: public fields on `bpack.Build`/`Receipt`
for Blood 0.0.25, `lib/bpack/run_image.blood` exposing `prepare_run`, and the
build worker `IoKind.NotPermitted` mapping. `pkg/` is copied from Blood
`v0.0.25`.

## Container model

Each container lives under `$HUSK_HOME/containers/<name>/`:

```
config.json    resolved argv/env/cwd/user/hostname and rootfs paths
state.json     status (created/starting/running/restarting/exited), init PID, exit code, error, restart count
stopped        marker written by explicit stop/kill/rm so restart policies do not revive the container
events.jsonl   append-only Docker-compatible event stream for the daemon
output.log     captured stdout/stderr for detached containers
pid            host PID of the container's PID 1 init while running
network.log    rootless network helper log (pasta or slirp4netns)
network.pid    temporary PID of the rootless network helper while running
rootfs/        overlay mount target (overlay mode) or extracted rootfs
upper/, work/  per-container overlay writable layer and workdir
```

Named volumes live under `$HUSK_HOME/volumes/<name>/` and persist until
removed with `husk volume rm` / `Docker DELETE /volumes/{name}`. The
container `config.json` stores resolved mount entries (`kind`, `name`, `source`,
`target`, `read_only`). A per-user rootless hub keeps its socket, PID, and log
in `$HUSK_HOME/rootless-hub.{sock,pid,log}` while rootless bridge
containers are active; it exits about a second after the last one stops.

Container names are `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`.

## Networking

- **`none`** — isolated network namespace with loopback only (rootless default).
- **`host`** — container shares the host network namespace (works rootless;
  no `-p` needed or allowed).
- **`bridge` (rootful)** — on first use husk creates bridge `husk0`
  (`10.88.0.0/16`, gateway `10.88.0.1`), enables IPv4 forwarding and bridge NAT,
  and allocates an IP per container from the container configs. At start the
  launcher creates a veth pair via rtnetlink implemented in Blood, moves the
  container end into the new network namespace with `IFLA_NET_NS_FD`, attaches
  the host end to `husk0`, assigns the address, brings links up, and installs
  the default route. No `ip` subprocesses are spawned. On the legacy iptables
  backend, `iptables-restore` batches NAT/port rules with per-rule fallback; on
  the `nf_tables` backend (`iptables-nft`), rule mutation is done in Blood over
  netlink batches in a private `ip husk` table (bridge NAT/forward and
  published-port DNAT/accept rules tagged by rule userdata), with `iptables`
  fallback. Port publishing (`-p`) adds DNAT rules for `PREROUTING`/`OUTPUT`
  and a `FORWARD` accept rule; `-p HOST_IP:HOST:CONTAINER` adds a destination
  address match. `stop`/`rm` cleanup removes the rules and deletes the veth
  host end. `husk network nft-selftest` verifies the in-Blood nftables
  mutation path live in a fresh user+network namespace.
- **`bridge` (rootless default)** — uses the persistent per-user hub: each
  container gets a unique `10.88.0.0/16` address on `eth0` via veth attached to
  the hub bridge (so containers on the default rootless bridge can reach each
  other directly), while a per-container `pasta` from the `passt` package (or
  `slirp4netns` fallback) runs on `eth1`/`tap0` with `10.0.2.0/24` addressing
  (`10.0.2.100/24`, gateway `10.0.2.2`, DNS-forwarded `10.0.2.3`) for outbound
  traffic, DNS, and published ports. If neither helper is installed, create
  fails with an install hint. `pasta` runs with `--config-net`; `-p` maps to
  `-t`/`-u` rules (or `none` when no ports are published), including IPv4 and
  bracketed IPv6 host address binding. `slirp4netns` runs with `--configure` and
  uses its API socket for `add_hostfwd` port rules (IPv4 host binding only).
  The helper PID is kept in `network.pid` and terminated/cleaned up when the
  container exits. Rootless bridge is explicit (`--network bridge`); the default
  remains `none`, and `host` is still the fastest rootless path. Stdio to the
  hub is passed via `SCM_RIGHTS`.
- **IPv6** — when the host has IPv6 enabled, bridge containers receive a
  deterministic ULA address in a `/64` derived from the IPv4 subnet
  (`10.a.b.c/16|24` -> `fd00:a:b:c::/64`, gateway `::1`, container host bits
  from the last two IPv4 octets), so same-network containers switch over IPv6
  on `eth0`. The per-container helper provides IPv6 outbound/DNS on
  `eth1`/`tap0` (`pasta`: `fd00:2::100/64` via `fd00:2::2`, DNS
  `fd00:2::3`; `slirp4netns`: `fd00::100/64` via `fd00::2`, DNS `fd00::3`).
  Rootful bridges also assign the derived gateway/container IPv6 addresses for
  local bridge connectivity. IPv6 host port publishing (`[::1]:HOST:CONTAINER`)
  is supported with rootless `pasta`; slirp4netns and rootful publish reject it
  explicitly. Custom networks store `ip6_subnet`/`ip6_gateway`, export
  `EnableIPv6` in the Docker network API, and accept IPv6 IPAM entries.
- **custom networks (rootless)** — the same hub owns one user namespace plus an
  L2 network namespace with a bridge per network (`husk<id8>`); each container
  gets a unique IP from the network subnet on `eth0`/veth and the per-container
  helper runs on `eth1`/`tap0` for outbound/DNS/ports. Containers on the same
  network switch directly and different networks stay isolated. Rootless bridge
  containers share the hub user namespace; the hub exits about a second after
  the last container stops.
- **live network attach/detach** — `network connect NETWORK CONTAINER` and
  Docker `/networks/{id}/connect` allocate an endpoint (IPAM/IPv6, `eth2+`
  interface, `ba<id><slot>` veth) and, for a running rootful container or a
  running rootless bridge container, attach it to the target bridge live
  through the hub (rootless) or rtnetlink (rootful). The endpoint is stored in
  `config.attachments`; container/network inspect shows per-network addresses
  and `network disconnect` removes the veth/interface live. Attachments are
  recreated on container start/restart and cleaned up on stop/rm. Connecting
  to a host-networked container is rejected; rootless non-bridge (`none`/`host`)
  containers still update metadata only, and detaching a container's primary
  network keeps the legacy metadata-only behavior.
- **service discovery / embedded DNS** — bridge containers get a bind-mounted
  `/etc/hosts` generated from all peers that share any network (primary or
  secondary attachment, IPv4 and IPv6 addresses; container names and hostnames)
  and updated in place on create/start/stop/rm and network connect/disconnect.
  Each bridge container also runs a small DNS proxy bound to `127.0.0.11:53`
  in its own network namespace (as an internal sibling process after the
  workload so workload PID stays 2). A/AAAA/ANY queries for names in `/etc/hosts`
  are answered locally with TTL 1; other queries are forwarded over UDP to the
  container's upstream resolvers (rootless: the `pasta`/`slirp4netns` helper
  DNS, `10.0.2.3` plus the helper IPv6 DNS when active; rootful: non-loopback
  nameservers from `/run/systemd/resolve/resolv.conf` or `/etc/resolv.conf`,
  overridable via `HUSK_DNS_UPSTREAM=a[,b]`). Rootless `pasta` may hold a
  wildcard IPv6 UDP/53 socket in the container namespace, so the proxy sets
  `SO_REUSEADDR`/`SO_REUSEPORT` for its address-specific bind.
- Container `/etc/resolv.conf` for `bridge` containers points at
  `nameserver 127.0.0.11`. Rootful `host` mode copies the host resolv.conf;
  rootless `none` leaves the image/rootfs default; if no usable upstream DNS
  server is found the proxy is disabled and fallback behavior is retained.

## Mounts and volumes

- **Bind mounts** resolve the host source to an absolute path (expanding `..`
  and symlinks) at container create time. A missing host bind source is created
  as a directory. The launcher creates the container-side target (directory or
  regular file matching the source), bind-mounts it inside the private mount
  namespace, and remounts it with `MS_NOSUID|MS_NODEV` plus `MS_RDONLY` when
  `:ro` or `readonly` was requested. The root mount is likewise remounted
  `nosuid,nodev` (and read-only with `--read-only`). Host ownership and
  permissions still apply; rootless containers running a non-root `USER` need
  a host directory writable by that mapped user (for example `chmod 0777`).
- **Named volumes** are directories under `$HUSK_HOME/volumes/<name>`.
  Referencing a named volume auto-creates it, and it survives container
  `stop`/`rm` and can be shared by multiple containers. Rootless volume
  directories are made `0777` so non-root container users can write despite
  unprivileged users not being able to chown into their subordinate UID range;
  rootful new volumes are owned by the configured non-root container user.
  `volume rm`/Docker `DELETE /volumes/{name}` refuses while any container
  references the volume (Docker `force` bypasses that check).
- Both mount types are attached before `pivot_root`; the rootfs read-only
  remount (`--read-only`) only marks the root mount read-only, so volumes remain
  writable unless individually mounted read-only.
- Not implemented yet: anonymous volumes, populating a new volume from image
  directory contents, volume drivers, bind propagation options (`rshared`, etc.),
  and SELinux relabel options (`z`/`Z`).

## Daemon lifecycle, restart policies, and events

- **Restart policies:** `--restart no|on-failure[:N]|always|unless-stopped`
  (and Docker `HostConfig.RestartPolicy`) are stored in `config.json`.
  The supervisor records `restarting` state and increments `restart_count`,
  retries failures with exponential backoff (100 ms doubling up to 5 s), and
  stops retrying after N `on-failure` retries. Explicit `stop`, `kill`, or
  `rm -f` writes the `stopped` marker so a manual stop is not undone by the
  policy; `start` clears it. `always` and `unless-stopped` both restart while
  the supervisor is alive; on daemon startup `husk daemon` resurrects
  stopped-at-boot containers with `always` (and `unless-stopped` without the
  stopped marker). `--rm` and a non-`no` restart policy are rejected as
  conflicting.
- **`GET /events`:** streams Docker-compatible event JSON from
  `$HUSK_HOME/events.jsonl` (chunked response) for container
  `create/start/die/stop/kill/destroy`, image `pull/delete`, volume
  `create/destroy`, and network `create/destroy`. Filters: `type`,
  `event`/`action`, `container`, `image`, `volume`, and `label` (container
  events include a `Labels` map in the event log; both Docker object and array
  filter encodings work). `since`/`until` accept Unix seconds, RFC3339, or
  relative durations and historical reads work with `since`; `until` in the
  past returns matching events and ends the stream.
- **Systemd user service:** install with
  `./scripts/install-systemd-user.sh target/husk`. The script writes
  `husk.service` and socket-activated `husk.socket` under
  `~/.config/systemd/user/`, enables the socket, and points `DOCKER_HOST` at
  `unix://$XDG_RUNTIME_DIR/husk.sock`. The service uses
  `KillMode=process` so stopping/restarting the daemon does not kill running
  container supervisors; the daemon also accepts systemd socket activation
  (`LISTEN_FDS=1`, fd 3).

## How a run works

1. **Prepare image** — `bpack.prepare_run` resolves the image from the local OCI
   store or pulls the manifest/config/layers via the vendored registry client.
   Blobs are verified by SHA-256. By default, layers are unpacked once into the
   shared cache (`$BPACK_STORE/.cache/roots/<hash>`) and the container gets fresh
   `upper/` + `work/` dirs. A probe in the same namespace configuration verifies
   overlayfs mountability; if unavailable, it falls back to extracting layers
   directly into `rootfs/`.
2. **Resolve config** — user lookup from the image's `/etc/passwd` and
   `/etc/group`, environment merge, safe working-directory validation, and
   Docker's ENTRYPOINT/CMD rules.
3. **Supervisor** — `start` forks a small supervisor child that records state,
   optionally detaches stdio to `output.log`, and spawns the namespace launcher.
4. **Launcher** — for non-root callers it creates a user namespace; the parent
   either writes the single-ID `0:0` map or, with `uidmap` installed and
   `/etc/subuid`/`/etc/subgid` configured, maps via `newuidmap`/`newgidmap`
   (container 0 -> host user, ids 1..N -> subordinate range). It then unshares
   mount, UTS, IPC, PID, and network namespaces. The PID 1 child brings up loopback, mounts
   the overlay/extracted rootfs, mounts `/proc` and a `/dev` tmpfs with standard
   devices, sets the hostname, `pivot_root`s, creates the workdir, and starts the
   Blood PID 1 init.
5. **PID 1 init** — stays as container PID 1, forks the workload as PID 2, reaps
   orphaned/zombie children via `SIGCHLD` + `signalfd`, forwards
   `SIGHUP/INT/QUIT/USR1/USR2/TERM/WINCH` to the workload, and exits with the
   workload's exit status (`128 + signal` when killed). POSIX signals are blocked
   in the init and unblocked in the workload before `exec`.
6. **Lifecycle** — `state.json` is written atomically; `stop` signals the stored
   init PID and waits for the supervisor to record exit; `kill` signals directly;
   `rm` removes the container directory once stopped (or with `-f`).

## Build and test

Requires Blood 0.0.25 with Clang 16+.

```sh
blood check
blood test lib/runtime/spec_tests.blood lib/runtime/pty_tests.blood lib/bpack/run_image_tests.blood \
    apps/husk/main_tests.blood apps/husk/model_tests.blood \
    apps/husk/network_tests.blood apps/husk/cgroup_tests.blood \
    apps/husk/mounts_tests.blood apps/husk/daemon_tests.blood
blood build husk.main -o husk
./scripts/build-static.sh      # statically linked target/husk
python3 scripts/bench.py --bin target/husk   # benchmark / regression gate
```

Unit tests run without namespaces and cover argv/env/user/workdir parsing, local
OCI resolution, extracted and overlay rootfs preparation, JSON config/state
storage, labels/health/network metadata, pty allocation/winsize, name
validation, and signal parsing.

### Rootless setup (Ubuntu 24.04+)

Rootless Linux containers need two host pieces:

1. **Unprivileged user namespaces.** Ubuntu sets
   `kernel.apparmor_restrict_unprivileged_userns=1`, which confines processes
   that create a user namespace to a restricted AppArmor profile. Install the
   narrow profile for the built binary (path is baked in, so use the path you
   will execute):

   ```sh
   sudo ./scripts/install-userns-profile.sh target/husk
   ```

   The profile source is `config/apparmor/husk`; it grants only `userns`
   permission to that binary. Re-run the installer if the binary path changes.

2. **Subordinate ID mapping for non-root image users** (`USER 1000:1000`).
   Install the setuid helpers and ensure `/etc/subuid`/`/etc/subgid` have a
   range for your user:

   ```sh
   sudo apt-get install -y uidmap
   grep "^$(id -un):" /etc/subuid /etc/subgid
   # If missing:
   # sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$(id -un)"
   ```

   `husk` maps container uid 0 to your host user and container ids
   1..N to your subordinate range via `newuidmap`/`newgidmap`. Without these
   pieces, rootless runs still work for root-user images with the single
   0:0 mapping, and non-root `USER` images fail with an explicit message.

3. **Optional rootless bridge networking.** Install `passt` (preferred,
   provides `pasta`) and/or `slirp4netns`:

   ```sh
   sudo apt-get install -y passt slirp4netns   # Debian/Ubuntu
   # Fedora/RHEL: shadow-utils (uidmap), passt, slirp4netns
   ```

   Package names vary by distribution (`passt` provides `pasta`; `uidmap` is
   `shadow-utils` on Fedora/RHEL). Without either helper, rootless `none` and
   `host` still work; `--network bridge`/`-p` fail with an install hint.
   Validated with Ubuntu's `passt` `0.0~git20260728` and `slirp4netns` 1.3.3.

Then run the rootless integration test as your normal user:

```sh
./scripts/integration-rootless.sh target/husk
```

It builds a `scratch` image with `USER 1000:1000`, runs it rootless with the
overlay rootfs, and checks uid/gid, PID 1 init, and logs. It also exercises
named volume persistence/sharing/removal, read-only mounts, `--read-only` rootfs
with writable volumes, bind mounts (directory and file), and invalid mount
rejection. When `pasta` or `slirp4netns` is in `PATH`, it also checks rootless
bridge networking, a published port, outbound access via the gateway, and
helper cleanup.

### Deploy, proxy, and TLS integration test

Run as an ordinary user with the same rootless prerequisites:

```sh
./scripts/integration-deploy.sh target/husk
```

It verifies rolling native deploys (healthy replacement, old container
retirement, failed rollout keeping the healthy revision), plain HTTP host
routing, the `/_husk` dashboard, and TLS 1.3 termination against a
generated certificate when `openssl` is installed.

### Docker Compose

When `pasta` or `slirp4netns` is available, the stock `docker compose` CLI works
against `husk daemon` for simple stacks (`up -d`, `ps`, `down`, networks,
labels, healthchecks). `scripts/integration-docker.sh` runs a compose smoke test
when `docker compose` and a rootless network helper are present.

### Rootful integration test

Run this under sudo (or on a host where namespaces are not restricted):

```sh
sudo ./scripts/integration.sh target/husk
```

The script builds a static scratch image and checks: foreground run with PID 2
and parent PID 1, uid/gid, UTS hostname, workdir, env, exit-code propagation,
ephemeral cleanup, overlay config + persistent upper marker, detached `run -d`,
`ps`, `logs`, `stop` signal forwarding (exit 143), `rm`, `create` + `start`,
`--keep`, and (when `curl` is available) a bridge container with a published
port served by `tests/fixtures/netserver.c`. Exit code `77` means namespaces are blocked and the test was skipped.
The work tree is created under `target/` (not `/tmp`, which is often tmpfs) so
the overlayfs test exercises the real overlay path.

## Performance notes

Fast paths in the current build:

- **Overlay probe cache:** the first successful overlayfs probe is recorded in
  `$HUSK_HOME/overlay_probe` (keyed by uid + image store) so later
  `create`/`run` calls skip the fork/user-namespace/mount probe. Delete that
  file to force a re-probe, or set `HUSK_ROOTFS=extract` to bypass overlay.
- **Single atomic state/config write:** config/state updates use one atomic
  `std.sys.Fs.write` (temp+rename) instead of double-staging.
- **Short poll intervals:** supervisor pidfile and state polling use 1–2 ms
  sleeps for low-latency startup.
- **In-Blood rtnetlink and nftables:** bridge, veth, address, route, and link
  cleanup are netlink requests from Blood; rootless `none` and `host` do no
  network setup subprocesses. Rootless `bridge` uses the persistent hub's
  shared bridge/veth plus per-container `pasta`/`slirp4netns` for outbound/
  ports. On rootful hosts using the nft backend, bridge/port rule mutation
  uses in-Blood nftables netlink batches (`ip husk` table) with comment
  userdata and GETRULE handle discovery; legacy iptables and fallback paths
  batch via `iptables-restore --noflush` with per-rule fallback.

- **Fine-grained startup/stop polling:** supervisor pidfile, run/start state,
  and stop waits poll at 200 µs; the duplicate empty-log write on first start
  is skipped.
- **Repeatable benchmarks:** `scripts/bench.py` builds a scratch image once and
  measures `ps`, `create+rm`, ephemeral `run`, `exec`, `stop+start`,
  `stop+rm+run -d`, and `images`. It can write a JSON baseline and gate
  regressions:
  ```sh
  python3 scripts/bench.py --bin target/husk --runs 10 --warmup 2 --json target/bench.json
  python3 scripts/bench.py --bin target/husk --baseline target/bench.json --check 20
  python3 scripts/bench-extended.py --bin target/husk --json target/bench-extended.json
  python3 scripts/bench-state.py --bin target/husk --json target/bench-state.json
  python3 scripts/bench-proxy.py --bin target/husk --json target/bench-proxy.json
  ```

`bench-state.py` measures create/remove with 48 bridge peers, reading a 64 MiB
log (peak RSS with GNU `time`), and filtering 25,000 events. `bench-proxy.py`
samples the HTTP worker's Linux `VmHWM` and bytes delivered while the backend
holds back the last byte of a 32 MiB response.

Reference rootless timings on the development machine (static binary, ext4
work dir, warm image cache; per-command mean over 8 runs):

| Operation | Mean |
|---|---:|
| `run` ephemeral (`/hello`) | 27.6 ms |
| `create` + `rm` | 9.3 ms |
| `exec` (running container) | 2.9 ms |
| `stop` + `start` | 19.5 ms |
| `stop` + `rm` + `run -d` | 27.2 ms |
| `ps` / `images` | 1.4 / 1.2 ms |

`scripts/bench-extended.py` measures the paths `bench.py` does not: image builds
(including peak RSS), concurrent start/exec/stop fan-out, per-container idle
RSS/CPU, and rootless bridge request latency/throughput when `pasta` or
`slirp4netns` is available. Development-host reference (8 containers, 64 MiB
build payload, `pasta`):
`build_small` 5.4 ms / 4.1 MiB RSS, `build_large` 95.1 ms / 4.1 MiB RSS,
`build_many_files` (2000 files) 38.3 ms / 4.7 MiB RSS,
concurrent start 8 containers 16.4 ms total (~2.1 ms each),
concurrent exec 8 commands 2.4 ms total (~3300 exec/s),
idle 5.7 MiB RSS and ~0% CPU per container,
concurrent stop 8 containers 10.6 ms total / 1.3 ms each,
`run --rm` 32.3 ms / 4.8 MiB RSS,
bridge request latency ~0.14 ms (~7100 req/s) and ~1.7 GiB/s TCP throughput.
Run it with:
```sh
python3 scripts/bench-extended.py --bin target/husk --runs 3 --warmup 1 \
    --containers 8 --large-mb 64 --json target/bench-extended.json
```
Profile note: `strace -c` shows `ps` at ~94 syscalls (mostly startup and
state/proc reads) and `exec` at ~290 syscalls dominated by `wait4`; build layers
and context payloads are streamed to disk in bounded chunks, so large builds no
longer scale RSS with payload size. Registry push uploads large blobs in bounded
`PATCH` chunks and confirms missing digest headers with ranged reads; layer
unpack streams verified blobs (gzip via a bounded temp file).

To compare the same operations against Docker (an existing daemon, or an
isolated rootless Docker daemon automatically launched when the system socket is
not accessible):

```sh
python3 scripts/bench-compare.py --bin target/husk --runs 10 --warmup 2 --json target/bench-docker.json
```

On the development host (rootless `husk` vs rootless Docker 29.10.2,
`--network none`, 10 runs after 2 warmups) mean times were: `ps` 1.13 vs
16.10 ms, `create+rm` 9.29 vs 63.43 ms, `run` ephemeral 26.27 vs 180.54 ms,
`exec` 2.24 vs 52.38 ms, `stop+start` 18.48 vs 165.34 ms, `stop+rm+run -d`
26.47 vs 215.70 ms, and `images` 1.10 vs 18.57 ms. See
[`DOCKER_COMPARISON.md`](DOCKER_COMPARISON.md) for caveats (rootless Docker only
in that run, no network/build/throughput measurements).

**Note:** the overlay probe cache is positive-only; if overlay later becomes
unavailable, set `HUSK_ROOTFS=extract` or remove the cache file.

## Docker CLI compatibility

See [`DOCKER_COMPARISON.md`](DOCKER_COMPARISON.md) for a feature-by-feature comparison of `husk` and Docker, including partial support and current gaps.

Run `husk daemon` and point the stock Docker CLI at it:

```sh
husk daemon --socket /tmp/husk.sock &
export DOCKER_HOST=unix:///tmp/husk.sock
docker version
docker images
docker pull alpine:3.22
docker run --name demo alpine:3.22 /bin/echo hello
docker run --rm --name gone alpine:3.22 /bin/echo cleanup
docker volume create data
docker run --name store -v data:/data alpine:3.22 /bin/sh -c 'echo hi > /data/msg'
docker volume ls && docker volume inspect data
docker run --name bind --mount type=bind,source=/host/config,target=/config,readonly site:local
docker run -d --name svc --restart unless-stopped -p 8080:80/tcp site:local
docker exec svc /bin/sh -c 'echo inside'
docker events --filter type=container &
docker build -t built:local .
docker build -f Dockerfile.alt --iidfile iid.txt -t built:alt .
docker save -o built.tar built:local && docker load -i built.tar
docker logs svc
docker stop svc && docker rm svc && docker volume rm data
```

Implemented API subset: `/_ping`, `/version`, `/info`, image list/inspect/remove,
`POST /images/create` (pull into the bpack OCI store), container create/start/
stop/kill/rm/list/inspect/logs/wait/exec, exec start/inspect (`/exec/{id}/start`,
`/exec/{id}/json`, `/containers/{id}/exec`), attach/hijack streaming for
foreground `docker run` and interactive `docker run -it`/`docker run -i`,
TTY/pty allocation with `POST /containers/{id}/resize` and
`POST /exec/{id}/resize`, `docker exec -it`/`-i`/`-d`, `POST /build` (legacy Docker build endpoint wired to
`bpack.build`), `POST /grpc` + `POST /session` (local BuildKit/buildx
compatibility shim wired to `bpack.build`), `HostConfig.AutoRemove`/`--rm`,
`HostConfig.RestartPolicy`,
`GET /metrics` Prometheus text metrics (container state counts, images, volumes,
custom networks, liveness/build info), `GET /events` streaming with filters and `since`/`until`, container
pause/unpause/restart/rename/top/stats/export/changes/commit endpoints,
container archive copy (`/containers/{id}/archive`), image save/load/import,
push (`POST /images/{name}/push`), search (`GET /images/search`), richer image
inspect metadata (config/rootfs/layers) and container HostConfig limits, and
image/container/volume prune (`POST /images/prune`, `/containers/prune`,
`/volumes/prune`),
(`/images/get`, `/images/{name}/get`, `/images/load` for Docker-format
`manifest.json` tar archives), container labels and filters (`name`, `id`,
`status`, `label`, `ancestor`), healthchecks (`State.Health`),
Docker networks API (`/networks` list/inspect/create/connect/disconnect/rm/prune
with labels/IPAM metadata and built-in `bridge`/`host`/`none`), host
`Binds`/`Mounts` on container create, container `Mounts` metadata in
inspect/list, and volume list/create/inspect/remove endpoints (`/volumes`,
`/volumes/create`, `/volumes/{name}`). Stock `docker compose` `up`/`ps`/`down`
works for simple stacks when a rootless network helper is available (or
rootful). TTY/pty `docker run -it`/`-i`, `docker exec -it`/`-i`/`-d`, and
`/containers/{id}/resize` + `/exec/{id}/resize` are implemented. Docker's default network mode maps to `bridge` when rootful
or when a rootless `pasta`/`slirp4netns` helper is available (otherwise rootless
images default to `none` for simple local runs).

Build notes: Docker CLI 29's default `docker build`/buildx flow is handled by
a local BuildKit compatibility shim on `POST /grpc` (h2c/gRPC) with a reversed
`POST /session` HTTP/2/gRPC connection. The session child process exposes a
daemon-scoped control socket (0700 directory, 0600 socket, same-UID peers)
and speaks BuildKit's `moby.filesync.v1.FileSync/DiffCopy`
protocol to stream the context and Dockerfile directly from the client (so the
CLI does not need to share a filesystem with the daemon for filesync contexts),
and `moby.upload.v1.Upload/Pull` for stdin tar contexts. Remote HTTP(S) tar /
tar.gz contexts are downloaded and extracted; git contexts are cloned with the
host `git` executable (supports `#ref:subdir`). Solve and filesync/upload
messages are capped at 16 MiB. Filesync and uploads allow 2 GiB per transfer;
build archives and filesync allow 200,000 entries. Received contexts reject
duplicate normalized paths and symlink parents and strip special mode bits.
Only grant trusted clients access to the daemon: builds can still use local
paths, host Git and remote URLs. A local CLI path remains the
fallback when no active session is available. Supported CLI options include
`-t`/`--tag` (including repeated tags), `-f`/`--file` (including `-f -` from
stdin), `--build-arg`, `--label`, `--target`, `--platform` (`linux/amd64` or
`linux/arm64`), `--no-cache`, `--pull`, `--iidfile`, `--quiet`, `--load`,
`-o`/`--output type=oci|local|tar,dest=PATH` (OCI archives are accepted when
sent by a client that supports them; stock Docker's docker driver may reject
non-image exporters client-side), `--push` (tagged image push through the
daemon push path, or `type=registry` exporter through bpack), and
`--policy disabled=true` (ignored; other policy values error). Stock buildx
policy preflight rejects remote contexts unless `--policy disabled=true` is
passed because the shim does not implement `ListWorkers` capability responses.
Unsupported: zip/tar.xz remote archives, OCI layout or custom `--output` types
beyond local/tar/oci, registry exporter `type=image` without push, and build
caches/secrets/SSH mounts; failures return gRPC errors. BuildKit progress is
streamed as a coarse `husk build` vertex status (started/completed) on the
`Control/Status` stream; `-q` prints the image ID. The legacy `POST /build`
endpoint remains available for `DOCKER_BUILDKIT=0 docker build` with a tar
context and supports `t`, `dockerfile`, `target`, `buildargs`, `nocache`,
`pull`, and `platform`. Non-TTY exec merges command stdout/stderr into the
stdout stream; TTY/stdin/detached exec are supported.

TTY/pty handling covers interactive foreground `run -it`, `exec -it`, stdin
streaming, and window resize; attaching a new client to an already-running TTY
container still replays logs rather than taking over its pty (attach before
start works, which is what `docker run -it` and `start -ai` do). A systemd user
unit is provided by `scripts/install-systemd-user.sh`.

## Current limitations

- x86-64 Linux only (`pivot_root` syscall 155).
- Rootless mode maps uid 0 to the host user and subordinate IDs via
  `newuidmap`/`newgidmap` when `uidmap` is installed and `/etc/subuid` +
  `/etc/subgid` are configured; image files owned by other users in the layer
  are still unpacked as container root, so non-root `USER` images that require
  pre-chowned private files may need a rootful launch for now.
- Container mounts support bind paths, persistent named volumes, and
  per-container anonymous volumes from `-v /path` or image `VOLUME` declarations
  (cleaned up on `rm`/`--rm`); anonymous volumes start empty (image directory
  contents are not copied into them). No volume drivers, bind propagation
  modes, or SELinux relabel options yet. Rootless named volumes use `0777`
  directory permissions; rootless bind mounts rely on host ownership and
  permissions (a non-root container user needs a writable host directory).
- Rootless bridge networking requires an external `pasta` (`passt`) or
  `slirp4netns` helper on the host. Default `--network bridge` and custom
  networks allocate unique IPv4 addresses from the shared hub bridge subnet
  (`10.88.0.0/16` for default bridge, `10.89.N.0/24` or explicit `/16`/`/24`
  for custom networks) and use the helper's `10.0.2.0/24` interface for
  outbound/DNS/ports. IPv6 uses deterministic ULA `/64`s on `eth0` plus helper
  IPv6 addressing/DNS on `eth1`/`tap0`; IPv6 host port binding needs `pasta`.
  An in-Blood user-mode network backend is not implemented yet. Rootless
  `none`/`host` need no helper.
- Rootful bridge uses in-Blood nftables netlink mutation on nft backends and
  `iptables`/`iptables-restore` on legacy backends; no IPv6 NAT/publishing yet
  (derived IPv6 addresses/gateway are assigned on rootful bridges for local
  connectivity). Rootful bridge containers use the same embedded 127.0.0.11
  DNS proxy with non-loopback host resolvers as upstream. Custom rootful networks (created via CLI/API) get an
  isolated bridge `husk<id8>` and their own subnet/gateway/NAT/forward rules;
  supported subnets are IPv4 `/16` and `/24` (default `10.89.N.0/24`, gateway
  `.1`), and IPAM assigns addresses inside that subnet. Rootless custom networks
  use the persistent per-user rootless hub with a per-network bridge `husk<id8>`
  and unique container IPs from the network subnet; containers on the same
  network (including default rootless `bridge`) switch directly via
  veth/bridge, while `pasta`/`slirp4netns` handles outbound/ports/DNS on a
  second interface. All rootless bridge containers share the hub user namespace
  (treat containers on the same rootless network as sharing its trust domain).
  `network connect`/`disconnect` / Docker `/networks/{id}/connect` attach and
  detach secondary interfaces live for rootful and rootless bridge containers
  (rootless via a hub netlink operation with the target netns passed by
  `SCM_RIGHTS`; secondary interfaces are `eth2+`, and metadata is replayed on
  restart); rootless non-bridge containers and detaching a primary network
  remain metadata-only. The bridge/NAT base rules are shared
  and left in place after containers stop; run `sudo husk network cleanup`
  (or `sudo ./target/husk network cleanup`) to remove them when no bridge
  container is running. Per-container veth/port rules are removed automatically.
- Networking performance: link/bridge/veth/address/route setup is in Blood over
  rtnetlink (no `ip` processes). Rootful rule mutation is in-Blood nftables
  netlink batches on the nft backend, or `iptables-restore --noflush` batches
  with per-rule fallback on legacy iptables.
- On Ubuntu 24.04+, unprivileged user namespaces require the installed
  AppArmor profile (`scripts/install-userns-profile.sh`) or root/sudo.
- Default sandbox: workload capabilities are dropped (empty bounding/permitted/
  effective sets), `no_new_privs` is set, `SECBIT_NOROOT|SECBIT_NOROOT_LOCKED`
  is locked so uid 0 cannot reacquire capabilities on exec, and a Blood-built
  x86-64 seccomp filter denies escape-vector syscalls with `EPERM` (`unshare`,
  `setns`, `mount`, `ptrace`, `bpf`, `io_uring_*`, etc.). Runtime sockets are
  created `CLOEXEC` and inherited descriptors above stdio are closed before
  setup/exec, so daemon/hub sockets do not leak into workloads. Directly
  opened state/log/health files reject symlink targets (`O_NOFOLLOW`) and
  state/config/network/health reads are bounded to 4 MiB. Image/build handling
  is bounded too: layers cap at 2 GiB compressed or uncompressed and 500k
  entries (`BPACK_MAX_LAYER_BYTES`/`BPACK_MAX_LAYER_ENTRIES` can only lower
  these), images cap at 512 layers / 16 GiB downloads, manifests/indexes at
  8 MiB, configs at 16 MiB, and build trees at 2 GiB / 500k entries; build
  contexts cap at 200k entries and drop setuid/setgid bits. Build workers,
  registry workers and `RUN` children close inherited descriptors, and `RUN`
  roots are remounted `nosuid,nodev` with `no_new_privs`. Image archive load
  validates paths, rejects duplicate entries and symlinked sources, and caps
  entries (100k), manifests (256), tags (64 per manifest) and total size.
  Container/helper/hub process identities are pinned by pid plus `/proc/<pid>/stat`
  start time and boot id (pidfile sidecars keep the public PID files plain);
  stop/kill/rm and health/exec use `pidfd_open`/`pidfd_send_signal` when available
  so a recycled PID is never signalled. Container lifecycle mutations are
  serialized across CLI/daemon processes with advisory locks (creation has a
  home lock for IP allocation/name checks; start/stop/kill/rm share a per-container
  lock). A supervisor marker identifies live supervisors: if a supervisor dies
  unexpectedly, the next state read/lifecycle command reconciles the orphan by
  killing only the identity-verified container process, cleaning its bridge/helper
  state, and recording exit 255 with an error instead of leaving stale `running`
  state. There is no `--cap-add` or custom seccomp profile yet, and no `/sys` masking.
- `--memory/--cpus/--pids-limit` create a cgroup v2 and move the container into
  it before exec. Rootful uses `/sys/fs/cgroup/husk/<name>`; rootless uses
  the delegated user session cgroup (`/sys/fs/cgroup/user.slice/user-UID.slice/user@UID.service/husk/<name>`,
  or `HUSK_CGROUP_ROOT`). Rootless limits require systemd user cgroup
  delegation (`cpu`, `memory`, and `pids` controllers); without it the command
  fails with an explicit error rather than silently ignoring limits.
- PID 1 init stays root inside the namespace to reap/signal; the workload drops
  capabilities/user and enters seccomp before exec. This is not yet a fully
  hardened boundary for hostile multi-tenant workloads.
- `exec` joins a running container's user/mount/UTS/IPC/net/PID namespaces with
  `setns`; native `husk exec` and Docker API `exec` support TTY (`-t`),
  stdin (`-i`), and detached (`-d`) execution. Non-TTY exec merges stdout/stderr
  into the stdout stream. `attach` follows detached output and returns exit
  status; TTY clients attach before start (`docker run -it`, `docker start -ai`)
  and window resizes are forwarded, while attaching to an already-running TTY
  container does not take over its pty.
- Docker CLI 29's default `docker build` uses the BuildKit/buildx shim
  (`/grpc` + reversed `/session` with filesync/upload/FileSend-capable session
  control) wired to bpack. Filesync context/Dockerfile transfer, stdin
  Dockerfile and tar contexts, HTTP(S) tar/gzip and git contexts, OCI/local/tar
  exporters, `--push`, and coarse status progress are implemented; see Build
  notes above for the remaining limits (remote contexts via stock CLI need
  `--policy disabled=true` due to buildx policy capability preflight; zip/xz
  remote contexts and BuildKit cache/secret/SSH features are unsupported).
  Build features remain bpack's (not a hardened boundary for untrusted
  Dockerfiles); failures surface as gRPC errors. `DOCKER_BUILDKIT=0` still uses
  the legacy tar-context `/build` endpoint. Rootful custom Docker networks use
  isolated per-network bridges/subnets; rootless custom networks use the rootless
  hub's per-network bridges plus `pasta`/`slirp4netns` for outbound/ports; `docker
  network connect` on a running container reconfigures rootful/rootless-bridge
  netns live and shows per-network addresses in inspect.
- Restart policies are single-daemon/process-local: explicit `stop`/`kill`
  cancels restart, `always`/`unless-stopped` differ on daemon resurrection, and
  backoff is capped at 5 s. Events are a growing append-only `events.jsonl` file
  with filters and `since`/`until`. Events (8 MiB per record) and logs are read
  in 64 KiB chunks; followers restart at offset zero on inode replacement or
  observed truncation. Detached non-TTY logs rotate to one `.1`
  backup at 10 MiB by default (`HUSK_LOG_MAX_BYTES`), while TTY attach logs
  are not rotated yet. Health
  monitors run a host-side loop per started container; `CMD-SHELL` checks need
  a shell in the image. The proxy caps request headers (64 KiB / 128 lines) and
  bodies (8 MiB), rejects request `Transfer-Encoding`/chunked bodies with `400`,
  and returns `413`/`431` when a request exceeds those limits. HTTP and TLS
  proxy responses stream in 16 KiB chunks. Both proxy and daemon reject
  ambiguous framing and limit request reads to 30 seconds for headers and
  five minutes for bodies (TLS also has a shorter blocked-read budget). The Docker API
  daemon caps request headers at 64 KiB / 256 lines and bodies at 256 MiB by
  default (`HUSK_MAX_REQUEST_BYTES` overrides the body limit). Dockerfiles
  are read bounded/no-follow up to 16 MiB, and `image_archive` streams: load
  scans tar offsets with bounded chunks and streams only referenced
  configs/layers through a temporary workspace with incremental SHA-256 (no
  whole-archive or blob copies in memory); save streams layers through a
  bounded buffer and gzip decompression via a temporary file; the daemon
  streams saved archives to clients; bpack verifies/copies/exports blobs in
  bounded chunks, streams layer unpack (gzip via a bounded temp file), streams
  build-context/Dockerfile layers, and pushes large blobs in bounded chunks with
  ranged blob confirmation. Container `cp`/`diff`/`commit`/`export`/`import`
  operate on the merged overlay rootfs inside a private user+mount namespace
  (extract-layout changes materialize the image layers into a temp base tree).
  Pull streams large blobs in 4 MiB ranged GETs when the registry returns
  `206`, with a bounded full-read fallback for registries that ignore ranges.
  The proxy terminates TLS 1.3 with vendored `pkg/tls`
  (early pre-alpha/unaudited upstream); rootful custom networks create isolated
  per-network bridges (`husk<id8>`) with own subnet/gateway/NAT rules, while
  rootless custom networks use the persistent rootless hub's per-network bridges
  and per-container helpers for outbound/ports/DNS. Default rootless `bridge`
  remains a single per-container helper namespace. Native deploy
  specs are JSON and use fixed host ports where specified; rolling updates
  hold old and new replicas simultaneously only until health succeeds.
- Foreground runs inherit stdio (not captured to `output.log`); detached runs
  capture stdout/stderr to the log.
- Overlay writable state persists across stop/start; changing config/image
  requires a new container. Overlay requires a filesystem with xattr support
  (falls back to extracted rootfs).
- Rotated `output.log.N` backups are pruned with `husk logs prune --dry-run`;
  no log rotation for TTY attach sessions yet; log drivers `json-file`, `local`
  (same file rotation behavior), and `none` are supported, while external
  drivers (`syslog`, `journald`, `fluentd`, plugins) are rejected explicitly.
- Pulled images stay in the bpack cache; `images` lists local OCI layouts built
  or tagged with bpack/husk.
- bpack's image engine is not a hardened boundary for untrusted Dockerfiles;
  treat untrusted images/builds as a security-sensitive next milestone.
