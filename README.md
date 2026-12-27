<p align="center"><img src="assets/husk-logo-640.png" alt="husk logo" width="360"></p>

# husk

`husk` is a fast, rootless-first container runtime and CLI written in [Blood](https://github.com/anomalyco/blood). It runs OCI/Docker images and builds Dockerfiles on Linux x86-64 without Docker, containerd, runc, or a background daemon.

Image pulling, OCI storage, and Dockerfile builds reuse vendored [`anomalyco/bpack`](https://github.com/anomalyco/bpack) (`lib/bpack`, `lib/oci`). Namespaces, overlay rootfs, PID 1 init, lifecycle, networking, the optional Docker-compatible daemon, deploys, and proxy live in `lib/runtime` and `apps/husk`.

`husk` is an independent project and is not affiliated with or endorsed by Docker, Inc., Anomaly, or the Blood project.

> Status: early `0.1.0` release. Treat untrusted images/builds and hostile multi-tenant workloads as unsupported.

## Quick start

```sh
# Pull/run on demand; or build a local image.
husk run alpine:3.22 -- /bin/sh -c 'echo hello; hostname; ls /'
husk build -t site:local .

# Detached container, logs, exec, TTY, cleanup.
husk run -d --name web --network bridge -p 8080:80/tcp -v webdata:/data nginx:alpine
husk logs -f web
husk exec web -- /bin/sh
husk run --rm -it alpine:3.22 /bin/sh
husk stop web && husk rm web

# Resources, read-only rootfs, tmpfs, healthchecks, labels.
husk run --read-only --tmpfs /tmp --memory 256m --cpus 1 --pids-limit 128 site:local
husk run -d --name svc --label app=web --health-cmd /bin/true --health-interval 10s site:local

# Volumes, networks, deploys, proxy, and Docker-compatible daemon.
husk volume create data
husk network create --subnet 10.89.1.0/24 appnet
husk deploy apply -f stack.json
husk proxy --listen 0.0.0.0:8080 --tls-listen 0.0.0.0:8443 \
    --cert cert.pem --key key.pem --tls-host example.com
curl http://127.0.0.1:8080/_husk
husk daemon --socket /tmp/husk.sock &
```

## Commands

### Containers

| Command | Behavior |
|---|---|
| `run IMAGE [COMMAND...]` | Create and start; foreground by default, `-d` detaches. Pulls image on demand. |
| `create IMAGE [COMMAND...]`, `start [-a] NAME...` | Create without starting, or start/attach an existing container. |
| `stop [-t SECONDS] NAME...`, `restart [-t SECONDS] NAME...` | SIGTERM, then SIGKILL after the grace period (default 10s); restart runs in the background. |
| `kill [-s SIGNAL] NAME...`, `rm [-f] NAME...` | Signal (default SIGKILL) or remove stopped containers; `-f` removes active ones. |
| `pause NAME...`, `unpause NAME...` | Freeze/resume every process in the container PID namespace; stop/kill resume first. |
| `ps [-a]`, `inspect NAME` | List or inspect a container (then image); shows state, config, mounts, networks, health, labels. |
| `logs [-f] NAME`, `logs prune [--dry-run]` | Read/follow logs; prune rotated `output.log.N` backups. |
| `exec [-i] [-t] [-e K=V] [-w DIR] NAME [--] CMD...` | Enter namespaces with `setns`; supports stdin, TTY, env/cwd overrides, and detached API exec. |
| `attach NAME` | Follow detached output until exit and return its exit status. |
| `rename OLD NEW`, `stats [NAME...]`, `top NAME` | Rename, view resource usage, or list processes. |
| `events [--filter K=V]... [--since T] [--until T] [-f]` | Read JSON events; filters: `type`, `event`/`action`, `container`, `image`, `volume`, `label`; times accept Unix/RFC3339/relative durations. |
| `cp`, `diff`, `commit`, `export`, `import` | Copy files, diff rootfs against image, commit to an image, or import/export rootfs tar archives. |

### Images, storage, networking, and operations

| Command | Behavior |
|---|---|
| `images`, `inspect`, `tag SRC DST`, `rmi`, `prune [--dry-run]` | List, inspect, tag, remove, or prune local OCI images. |
| `build [-t TAG] [-f FILE] [--target S] [--build-arg K=V] [--label K=V] [--no-cache] [--pull] [--platform linux/amd64\|linux/arm64] [--authfile FILE] [-o type=oci,dest=FILE] CONTEXT` | Build with bpack’s Dockerfile engine. |
| `pull IMAGE`, `push [--authfile FILE] IMAGE [TARGET]` | Pull/push via bpack; large pulls use ranged GETs when supported. |
| `login`, `logout`, `search [--limit N] TERM` | Manage registry credentials and query Docker Hub. Credentials default to `REGISTRY_AUTH_FILE`, `$DOCKER_CONFIG/config.json`, or `~/.docker/config.json`. |
| `save [-o FILE] IMAGE...`, `load [-i FILE]` | Docker `manifest.json` tar save/load (`-o -` and omitted `-i` use stdio). |
| `volume create NAME`, `volumes`/`volume ls`, `volume inspect`, `volume rm NAME...` | Persistent named volumes under `$HUSK_HOME/volumes`; removal is refused while referenced (Docker API `force` bypasses). |
| `network create [--driver DRIVER] [--subnet CIDR] [--gateway IP] [--label K=V] NAME` | Custom bridge networks with IPv4 IPAM and optional IPv6 metadata. |
| `network ls`, `inspect`, `rm`, `connect`, `disconnect`, `cleanup` | Manage networks and live secondary endpoints; rootful `cleanup` removes `husk0` and base rules when no bridge container is running. |
| `network nft-selftest` | Exercise in-Blood nftables table/rule mutation in a fresh user+network namespace. |
| `deploy apply -f FILE`, `status [APP]`, `list`, `rm APP` | Native rolling JSON apps: replicas, health-gated replacement, previous revision kept on failed rollout, state in `$HUSK_HOME/apps`. |
| `proxy --listen ADDR [--tls-listen ADDR --cert FILE --key FILE --tls-host NAME]` | Host-routed HTTP/1.1 and TLS 1.3 reverse proxy, round-robin, `/_husk` dashboard. Routes to healthy running containers labeled `husk.proxy.host` and `husk.proxy.target`. |
| `daemon [--socket PATH]` | Docker Engine API-compatible Unix-socket daemon (default `$HUSK_HOME/husk.sock`; supports systemd socket activation). |

### `run` / `create` options

| Option | Behavior |
|---|---|
| `--name NAME` | Named container; otherwise a unique ID is generated. Names match `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`. |
| `-d`/`--detach`, `-i`/`--interactive`, `-t`/`--tty` | Background execution, open stdin, allocate a pty (combine `-it`), including resize handling. |
| `--keep`, `--rm` | Keep unnamed foreground files, or auto-remove on exit (conflicts with non-`no` restart policies). |
| `--log-driver json-file\|local\|none`, `--log-opt max-size=SIZE`, `--log-opt max-file=N` | Detached non-TTY log capture/rotation; `N` is 1..1000 (default 1). `HUSK_LOG_MAX_BYTES` is the size fallback; `none` discards output. |
| `--restart no\|on-failure[:N]\|always\|unless-stopped` | Supervisor restart policy with exponential backoff capped at 5s. |
| `-e KEY[=VALUE]`, `-w`/`--workdir DIR`, `--hostname NAME`, `--pull`, `--authfile FILE` | Environment, cwd, UTS hostname (default `husk`), force pull, registry auth file. |
| `--network none\|host\|bridge`, `-p [HOST_IP:]HOST:CONTAINER[/tcp\|udp]` | Rootful default is `bridge`; rootless default is `none`. Ports require bridge; IPv6 host binding `[::1]:...` works with rootless `pasta`. |
| `-v SOURCE:TARGET[:ro]`, `--mount type=bind\|volume,source=SRC,target=DST[,readonly]` | Bind mount when `SOURCE` starts with `/`, `.`, or contains `/`; otherwise named volume under `$HUSK_HOME/volumes`. Repeatable. |
| `-v /data`, image `VOLUME` | Materializes a per-container anonymous volume (empty, cleaned on `rm`/`--rm`). |
| `--read-only`, `--tmpfs DIR` | Read-only rootfs and fresh tmpfs mounts; volumes stay writable unless individually `:ro`. |
| `--memory`, `--memory-swap`, `--cpus`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--pids-limit`, `--blkio-weight` | cgroup v2 limits; rootless requires delegated systemd user controllers. |
| `--security-opt seccomp=unconfined\|default\|FILE\|JSON` | Built-in x86-64 deny list, disable it, or load a bounded Docker-style seccomp profile compiled to BPF. |
| `-l`/`--label K=V`, `--health-cmd`, `--health-interval`, `--health-timeout`, `--health-retries`, `--health-start-period` | Labels and host-side health monitoring with `starting`/`healthy`/`unhealthy` state and events. |

## Networking

- **`none`** — isolated loopback-only namespace (rootless default). **`host`** — shares the host network namespace.
- **Rootful `bridge`** — `husk0` (`10.88.0.0/16`, gateway `.1`) with in-Blood rtnetlink veth/address/route setup, NAT/forward rules, and port publishing. Rule mutation uses in-Blood nftables netlink batches (`ip husk` table) on nft backends or batched `iptables-restore` fallback. Per-container veth/rules are removed on stop/rm; base rules until `network cleanup`.
- **Rootless `bridge`** — explicit `--network bridge`; requires `pasta` (preferred) or `slirp4netns`. A persistent per-user hub owns one user namespace and L2 namespace with a shared bridge (`10.88.0.0/16` default or `husk<id8>` per custom network) for container-to-container veth switching. A per-container helper runs on `eth1`/`tap0` with `10.0.2.0/24` for outbound, DNS, and published ports. The hub shares its user namespace across rootless bridge containers (same-network trust domain) and exits about a second after the last container stops.
- **Custom networks** — isolated `husk<id8>` bridges; rootful supports IPv4 `/16` or `/24` with per-network NAT/forward rules and IPAM. Rootless uses hub bridges plus per-container helpers. `network connect`/`disconnect` attaches/detaches secondary `eth2+` endpoints live for running bridge containers and replays them on restart. Rootless non-bridge and primary-network detach remain metadata-only.
- **Service discovery and DNS** — bridge containers get an in-place synced bind-mounted `/etc/hosts` with peer container names/hostnames on shared networks, plus an embedded `127.0.0.11:53` DNS proxy. It answers A/AAAA from `/etc/hosts` and forwards other queries over UDP to the helper DNS (rootless) or host resolvers (rootful; override with `HUSK_DNS_UPSTREAM=a[,b]`). No network aliases or DNS cache parity.
- **IPv6** — when available, bridge networks derive a ULA `/64` from the IPv4 subnet (`fd00:a:b:c::/64`) for container-to-container traffic. Helpers provide IPv6 outbound/DNS. IPv6 host publishing is supported with rootless `pasta` only; rootful IPv6 has local bridge connectivity but no NAT/publishing.

## Storage, isolation, and state

- **Bind mounts** resolve host paths at create time, auto-create missing source directories, and remount inside the namespace with `MS_NOSUID|MS_NODEV` plus `MS_RDONLY` when requested. No propagation modes, SELinux labels, or rootless ownership translation. Rootless non-root container users need a host-writable path.
- **Named volumes** live under `$HUSK_HOME/volumes/<name>`, auto-create on first use, persist across stop/rm, and can be shared. Rootless directories are `0777` for mapped non-root users. **Anonymous volumes** from `-v /path` or image `VOLUME` are per-container, start empty (image directory contents are not copied), and are removed with the container. No volume drivers.
- **Rootfs** — shared unpacked layer cache overlaid with per-container `upper/` and `work/`; positive overlay probe cached in `$HUSK_HOME/overlay_probe`. If overlayfs is unavailable, falls back to extracted rootfs (`HUSK_ROOTFS=extract` forces this). Writable state persists across stop/start; changing config/image requires a new container.
- **Sandbox** — user (rootless), mount, UTS, IPC, PID, and network namespaces; empty capability bounding/permitted/effective sets; `no_new_privs`; locked `SECBIT_NOROOT|SECBIT_NOROOT_LOCKED`; default x86-64 seccomp deny list or validated JSON profile; read-only rootfs/tmpfs; `O_NOFOLLOW`/bounded reads; `CLOEXEC` sockets and fd closure. PID 1 is a Blood init that reaps zombies, forwards signals, and exits with workload status.
- **Process and lifecycle guarantees** — process identity pins PID + `/proc/<pid>/stat` start time + boot ID; signals use pidfds where available; lifecycle mutations use advisory lock files. A supervisor marker detects dead supervisors; state reads reconcile orphaned containers by killing only identity-verified processes and recording exit 255. Explicit stop/kill/rm writes a `stopped` marker so restart policies do not revive containers.
- **cgroup v2** — rootful `--memory/--cpus/--pids-limit` use `/sys/fs/cgroup/husk/<name>`; rootless uses the delegated systemd user cgroup (`.../user@UID.service/husk/<name>`, override `HUSK_CGROUP_ROOT`). Missing delegation/controllers fail clearly. No device or `io.max` limits.
- **State layout** — `$HUSK_HOME/containers/<name>/` (`config.json`, `state.json`, `output.log*`, `pid`/`.proc`, `rootfs/`, `upper/`, `work/`, `network.log`/`network.pid`/`network.ready`), `$HUSK_HOME/volumes/`, `networks/`, `apps/`, `events.jsonl`, `overlay_probe`, and `rootless-hub.{sock,pid,log}`.
- **Logs/events** — detached non-TTY logs rotate to `output.log` + backups (default 10 MiB, `.1`); TTY attach logs do not rotate. Events are append-only JSON lines (8 MiB record cap) with `GET /events` streaming and native `husk events`; logs/events are read in bounded 64 KiB chunks with inode-aware tailing.
- **Environment** — `BPACK_STORE` (default `$XDG_DATA_HOME/bpack/images`), `HUSK_HOME` (default `$XDG_DATA_HOME/husk`), `HUSK_ROOTFS=extract`, `HUSK_LOG_MAX_BYTES` (`0` disables rotation), `HUSK_MAX_REQUEST_BYTES` (daemon body cap, default 256 MiB), `HUSK_CGROUP_ROOT`, `HUSK_DNS_UPSTREAM`, `HUSK_BUILDKIT_TRACE`, `REGISTRY_AUTH_FILE`, `DOCKER_CONFIG`, `HUSK_SKIP_SYSTEMCTL`.

## Daemon and Docker compatibility

`husk daemon [--socket PATH]` serves a Unix-socket Docker Engine API subset (API `1.45`, no TCP/TLS) and supports systemd socket activation. Install/enable the user unit and socket with:

```sh
./scripts/install-systemd-user.sh target/husk
# unit uses KillMode=process so daemon restarts leave container supervisors alive
```

Supported Docker CLI/API areas: ping/version/info; images list/inspect/remove/pull/push/save/load/import/build and search; container create/start/stop/kill/rm/list/inspect/logs/wait/attach/exec/resize/pause/unpause/restart/rename/top/stats/export/changes/commit/archive; volume and network CRUD; host binds/mounts, labels/filters, health, restart policies, `--rm`, events, and Prometheus `/metrics` (liveness, container/image/volume/network gauges). Every response carries the `husk` server identity and metrics use `husk_*`. Simple `docker compose up -d`/`ps`/`down` stacks work when rootless networking helpers or rootful networking are available.

Docker CLI 29’s default `docker build`/buildx flow is handled by a local BuildKit compatibility shim (`POST /grpc` h2c/gRPC plus reversed `POST /session` HTTP/2/gRPC) backed by bpack:

- Filesync context/Dockerfile transfer, upload-provider stdin tar contexts, HTTP(S) tar/gzip and git contexts (`#ref:subdir`), local CLI fallback, and `-t`, `-f` (including `-f -`), `--build-arg`, `--label`, `--target`, `--platform`, `--no-cache`, `--pull`, `--iidfile`, `--quiet`, `--load`, `-o type=oci|local|tar,dest=...`, `--push`, and `--policy disabled=true`.
- Bounds: 16 MiB Solve/filesync packets, 2 GiB per filesync/upload transfer, 200k entries; duplicate/unsafe paths and symlink parents are rejected and setuid/setgid bits are stripped. Session control sockets are private, daemon-scoped, and same-UID only.
- Not supported: zip/tar.xz remote contexts, BuildKit cache/secret/SSH mounts, real per-step progress, full BuildKit frontend/session behavior, or registry `type=image` without push. Stock buildx policy preflight rejects remote contexts unless `--policy disabled=true` is passed because worker capability RPCs are not implemented; failures return gRPC errors; progress is a coarse `husk build` status vertex.
- Legacy `DOCKER_BUILDKIT=0 docker build` is supported through `POST /build` with tar contexts.

Only grant daemon access to trusted clients: builds can still reference local paths, host Git, and remote URLs, and image/build handling is not a security boundary for untrusted Dockerfiles.

## Build and test

Requires Blood `0.0.25` and Clang 16+.

```sh
export PATH="$HOME/.blood/bin:$HOME/.local/bin:$PATH"
export BLOOD_CC="$HOME/.local/bin/blood-clang"
blood check
blood lint runtime husk
blood test lib/runtime/*_tests.blood lib/bpack/run_image_tests.blood apps/husk/*_tests.blood
blood test lib/bpack/{dockerfile,engine,store,manifest}_tests.blood lib/oci/oci_tests.blood
./scripts/build-static.sh        # static binary at target/husk
blood build husk.main -o husk    # quick dev binary (gitignored)
```

### Rootless host setup

1. **Ubuntu 24.04+ AppArmor profile** — install for the exact binary path (the path is baked into the profile):
   ```sh
   sudo ./scripts/install-userns-profile.sh target/husk
   ```
   Re-run if the binary path changes. Without this, unprivileged user namespaces are restricted unless running rootful.
2. **Subordinate IDs** — install `uidmap` (`newuidmap`/`newgidmap`) and ensure `/etc/subuid` and `/etc/subgid` have a range for your user:
   ```sh
   sudo apt-get install -y uidmap
   grep "^$(id -un):" /etc/subuid /etc/subgid
   ```
   Without these, root-user images still work with the 0:0 mapping; non-root `USER` images fail clearly.
3. **Rootless bridge helpers (optional)** — install `passt` (provides `pasta`) and/or `slirp4netns`. Without either, rootless `none` and `host` work; `--network bridge`/`-p` fail with an install hint. On Debian/Ubuntu: `sudo apt-get install -y passt slirp4netns`; on Fedora/RHEL use `shadow-utils`, `passt`, `slirp4netns`.

### Tests and benchmarks

Run integrations with `target/husk` (rootless tests require the setup above; rootful `scripts/integration.sh` needs sudo, exit `77` means namespaces were blocked):

| Script | Coverage |
|---|---|
| `./scripts/integration-rootless.sh target/husk` | Rootless run/exec, overlay/extract rootfs, mounts/volumes, TTY, cgroups, health, logs, bridge networking, cleanup. |
| `./scripts/integration-native.sh target/husk` | Native lifecycle, log rotation, events, fs, save/load, login, rename, stats/top. |
| `./scripts/integration-docker.sh target/husk` | Stock Docker CLI/API, BuildKit/buildx shim, legacy `/build`, host/network/volume flows, Compose when available. |
| `./scripts/integration-deploy.sh target/husk` | Rolling deploys, proxy routing, dashboard, TLS 1.3, generated certs. |
| `./scripts/integration-push.sh target/husk` | Chunked push, ranged confirm/pull against a local fake registry. |
| `./scripts/integration-nft.sh target/husk` | In-Blood nftables netlink mutation in a fresh user+network namespace. |
| `./scripts/integration.sh target/husk` | Rootful lifecycle, PID 1, overlay, bridge/port publishing (sudo). |

Test work dirs are created under `target/` (ext4 when available) so overlayfs is exercised; set `HUSK_ROOTFS=extract` to force fallback. Optional unpacked `pasta`/`slirp4netns` live in untracked `target/test-tools/`; prepend `target/test-tools/usr/bin` or `target/test-tools/slirp-bin` to `PATH` if needed. `blood test lib/bpack/worker_tests.blood` requires unprivileged user namespaces for the test runner and can fail with `cannot map build user: errno 1` on restricted hosts; that is an environment limit, not a build failure.

Benchmark and regression scripts (see [`DOCKER_COMPARISON.md`](DOCKER_COMPARISON.md) for measured results):

```sh
python3 scripts/bench.py --bin target/husk --runs 10 --warmup 2 --json target/bench.json
python3 scripts/bench.py --bin target/husk --baseline target/bench.json --check 20
python3 scripts/bench-extended.py --bin target/husk --runs 3 --warmup 1 --containers 8 --large-mb 64
python3 scripts/bench-state.py --bin target/husk
python3 scripts/bench-proxy.py --bin target/husk
python3 scripts/bench-compare.py --bin target/husk --runs 10 --warmup 2
```

## Layout

```
workspace.blood
assets/             logo and icon branding
apps/husk/          CLI, lifecycle/supervisor, daemon, networking, deploy, proxy
lib/runtime/        syscall bindings, launcher, PID 1 init, overlay, namespaces
lib/bpack/          vendored image engine + prepare_run bridge
lib/oci/            vendored OCI helpers
pkg/                vendored Blood packages (v0.0.25)
config/             AppArmor userns profile and systemd user unit/socket templates
scripts/            build, installers, integration tests, benchmarks
tests/fixtures/     static payload and TCP echo server for integration tests
```

Vendored `lib/oci` and `lib/bpack` are from `anomalyco/bpack` (MIT, see `LICENSE.bpack`) with small local patches for Blood 0.0.25 and `prepare_run`; `pkg/` is copied from Blood `v0.0.25` (MIT, see `LICENSE.blood`). Project Wycheproof test vectors in `pkg/tls/` carry Apache 2.0 attribution in [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md).

## License

`husk` is released under the MIT License; see [`LICENSE`](LICENSE). Third-party attribution and license texts are in [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md).

## Current limitations

- **Platform and maturity:** Linux x86-64 only; single-host runtime `0.1.0`, not hardened for untrusted multi-tenant workloads. bpack image/build handling and vendored `pkg/tls` are not hardened boundaries.
- **Rootless isolation:** per-container user namespaces for rootless `none`/`host`; all rootless bridge containers share the hub user namespace. `uidmap`/subuid/subgid is required for non-root image users; some pre-chowned layer files may require rootful launch.
- **Networking:** rootless bridge requires an external `pasta`/`slirp4netns`; no in-Blood user-mode network backend, macvlan/overlay drivers, IPv6 NAT/publish on rootful, network aliases, or full DNS cache parity. Live attach/detach is metadata-only for rootless non-bridge containers and primary-network detach.
- **Storage:** no volume drivers, bind propagation modes, SELinux relabel options, or auto-population of anonymous volumes from image contents. Rootless named volumes use `0777`; bind ownership follows the host.
- **Security/resources:** fixed capability drop (no `--cap-add`/`--privileged`), per-container AppArmor/SELinux profiles unsupported, no device/`io.max` limits, no `/sys` masking. Rootless cgroups need delegated systemd user controllers.
- **Docker/BuildKit:** Unix-socket API only; practical subset of Docker Engine API (no remote API, Swarm, full Compose, system/context/plugin commands, external log drivers, or disk usage). BuildKit shim lacks cache/secrets/SSH mounts, zip/tar.xz remote contexts, real per-step progress, and multi-platform output; remote stock CLI contexts need `--policy disabled=true`.
- **Runtime behavior:** TTY attach to an already-running container replays logs rather than taking over its pty; TTY logs do not rotate; `attach` has no interactive stdin (use foreground run, `start -a`, or `exec`); foreground runs inherit stdio rather than `output.log`.
- **Operations:** base rootful bridge/NAT rules remain until `husk network cleanup`; rootless hub exits after idle; health monitors are host-side loops; `CMD-SHELL` needs a shell inside the image; proxy/daemon bounds are 64 KiB headers and 8 MiB/256 MiB default bodies with request timeouts.
