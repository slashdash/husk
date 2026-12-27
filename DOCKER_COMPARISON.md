# husk vs Docker: current feature comparison

This document compares the current `husk` implementation (version `0.1.0`,
Linux x86-64) against Docker Engine / Docker CLI as commonly used on a single
Linux host. It is a capability map, not a claim of complete Docker parity.

Legend: **Yes** = implemented and exercised; **Partial** = a useful subset or
with important caveats; **No** = not implemented.

`husk` is primarily a native Blood-written container runtime and CLI. It also
ships an optional Docker Engine API-compatible daemon so the stock Docker CLI
and simple Compose stacks can run against it.

## High-level comparison

| Area | Docker (single-host baseline) | husk |
|---|---|---|
| Architecture | Client → `dockerd` → containerd/runc/crun, optional BuildKit | Native CLI/lifecycle in `husk`; optional Unix-socket daemon; no containerd/runc/BuildKit required |
| OCI/Docker images | Yes | Yes, via vendored `bpack` OCI store and registry client |
| Dockerfile builds | Full BuildKit/Docker Engine builder | **Partial**: bpack's Dockerfile engine through native `husk build`, legacy `POST /build`, and a local Docker CLI `/grpc` BuildKit shim |
| Container lifecycle | Full Docker lifecycle | **Partial**: common lifecycle, restart policies, exec/attach/logs/TTY, health, labels |
| Docker CLI compatibility | Native | **Partial**: tested subset with Docker CLI 29; simple `docker compose` `up`/`ps`/`down` |
| Docker Engine API | Complete Engine API over Unix/TCP/TLS | **Partial**: Unix socket only, API `1.45`, common container/image/volume/network/exec/events endpoints |
| Networking | Bridge/host/none/overlay/macvlan/ipvlan, IPv4/IPv6, embedded DNS, rich drivers | **Partial**: none/host/bridge; rootful custom bridges and rootless `pasta`/`slirp4netns`; rootless hub L2 switching for default/custom networks; derived ULA IPv6 (pasta/slirp IPv6 outbound + pasta IPv6 host publish); embedded 127.0.0.11 DNS + synced `/etc/hosts` service discovery (no aliases) |
| Storage | Overlay2/other drivers, bind/named/anonymous volumes, volume drivers, `cp`/`export`/`commit` | **Partial**: overlayfs with extract fallback, bind + named volumes, read-only/tmpfs; no volume drivers or anonymous volumes |
| Isolation | Namespaces/cgroups plus rich capabilities, seccomp/AppArmor/SELinux profiles, userns, devices | **Partial**: namespaces, rootless userns/subuid, fixed cap drop, fixed seccomp deny list, read-only rootfs, cgroup v2 memory/cpu/pids |
| Orchestration | Swarm services, Compose, plugins; Kubernetes via ecosystem | **Partial native**: JSON `deploy apply` rolling replacement and built-in HTTP/TLS host proxy; no Swarm/Kubernetes |
| Observability | json-file/journald/fluentd etc., events, stats/top/info | **Partial**: rotating log file, `logs -f`, `events.jsonl` + `/events`, health state, basic info |
| Platform | Linux/Windows, multiple architectures | Linux x86-64 only; `linux/amd64` and `linux/arm64` build targets |
| Maturity / hardening | Mature multi-tenant engine and ecosystem | Early single-host runtime; not hardened for hostile multi-tenant workloads |

## Architecture and operation

| Feature | Docker | husk |
|---|---|---|
| Works without a background daemon | No (CLI talks to an engine) | **Yes** for native `husk run/create/exec/logs/...`; container supervisors live per container |
| Optional daemon | Required `dockerd` | **Yes**: `husk daemon` exposes a Unix-socket API; systemd user unit/socket activation included |
| Runtime dependencies | containerd/runc (or alternatives), iptables/nft, plugins | Static Blood binary; rootful networking also uses host `iptables`/`iptables-restore`; rootless networking uses `pasta` or `slirp4netns`; rootless IDs use `newuidmap`/`newgidmap` |
| State layout | `/var/lib/docker` and daemon metadata DB | JSON/OCI files under `$HUSK_HOME` and `$BPACK_STORE` |
| Remote daemon / TCP/TLS API | Yes | No; Unix socket only |
| Contexts / configuration management | Docker contexts, daemon.json, plugins | Environment variables (`HUSK_HOME`, `BPACK_STORE`, `REGISTRY_AUTH_FILE`, ...) |

## Images and builds

| Feature | Docker | husk |
|---|---|---|
| Pull/run OCI/Docker images | Yes | **Yes**; native `run` pulls on demand, daemon supports `POST /images/create` (`docker pull`) |
| Registry auth | `docker login`, credential stores | `REGISTRY_AUTH_FILE` / `--authfile` (`auth.json`/Docker `config.json`); no interactive/login credential manager |
| Image list / tag / remove / prune | Yes | **Yes** on native CLI (`images`, `tag`, `rmi`, `prune [--dry-run]`); daemon exposes list/inspect/delete and save/load |
| Image push | Yes | **Yes**: native `husk push` and daemon `POST /images/{name}/push` via vendored bpack (chunked uploads) |
| Image search / login / logout | Yes | **Partial**: native `login`/`logout` manage `auth.json`/Docker `config.json`; `search` and daemon `GET /images/search` query Docker Hub only (no registry catalog search or credential helpers) |
| Image save/load | `docker save` / `docker load` | **Yes**: native `husk save`/`load`, daemon `manifest.json` tar endpoints (`/images/get`, `/images/{name}/get`, `/images/load`), and Docker `import` (`POST /images/create?fromSrc=-`) plus native `husk import` |
| Image inspect | Rich config/digests/layers | **Partial**: native `inspect` prints bpack metadata; daemon image inspect exposes config, architecture/os, layer digests and RootFS diff IDs (no full history/author metadata) |
| Local image build | Docker Engine build / BuildKit | **Partial**: `husk build` and BuildKit/buildx shim use vendored `bpack`; supports Docker CLI options such as repeated `-t`, `-f` (and `-f -`), `--build-arg`, `--label`, `--target`, `--platform`, `--no-cache`, `--pull`, `--iidfile`, `--quiet`, `--load`, `-o type=local|tar|oci,dest=PATH`, `--push`, and HTTP(S) tar/gzip and git remote contexts (stock CLI remote builds need `--policy disabled=true`) |
| Legacy Docker build API | `POST /build` | **Yes**: legacy tar-context `POST /build` endpoint backed by `bpack.build`; used by `DOCKER_BUILDKIT=0 docker build` |
| Default Docker CLI 29 build (BuildKit/buildx) | Full BuildKit gRPC/session/filesync | **Partial shim**: h2c `/grpc` + reversed `/session`, filesync context/Dockerfile transfer, upload-provider stdin tar contexts, local CLI fallback, HTTP(S) tar/gzip and git remote contexts, OCI/local/tar exporters, `--push`, and coarse status progress; no zip/tar.xz remote contexts, secrets/SSH/cache mounts, or real per-step progress; remote CLI builds need `--policy disabled=true` |
| Advanced build features | BuildKit frontends, cache mounts/secrets/SSH, exporters, multi-platform builds | **Partial**: bpack supports multi-stage builds, base images, ARG/platform args, heredocs, `RUN --mount=type=cache`, and `RUN --network=none`; no full BuildKit frontend/session, secret/SSH mounts, custom exporters, or multi-platform output. `RUN` requires a native amd64 build stage |
| Build output | Local image, tar, OCI, registry push | Local image store, native `--output type=oci,dest=FILE`, and BuildKit shim `type=oci|local|tar,dest=PATH` plus `--push`/registry exporter (stock Docker's docker driver may reject OCI/non-image exporters client-side) |
| OCI layout/storage | Overlay2 image store, multiple drivers | bpack OCI layouts and shared extracted/overlay cache |

## Containers, lifecycle, and CLI

| Feature | Docker | husk |
|---|---|---|
| `run`, `create`, `start`, `stop`, `kill`, `rm`, `ps`, `logs`, `exec`, `attach`, `inspect` | Yes | **Yes** with the common flags documented in `README.md` |
| Detached containers and output capture | Yes, configurable log drivers | **Yes**: detached non-TTY logs captured and rotated (`--log-driver json-file|local|none`, `--log-opt max-size/max-file`, `HUSK_LOG_MAX_BYTES`) |
| Foreground stdio and TTY/pty | Yes | **Yes**: `run -it`, `exec -it`, stdin streaming, window resize; attaching a new client to an already-running TTY container replays logs instead of taking over the pty |
| `exec` | Yes | **Yes**: joins namespaces with `setns`; TTY, stdin, detached (`-d`), env/cwd overrides; non-TTY output merges stdout/stderr |
| Restart policies | Yes | **Yes**: `no`, `on-failure[:N]`, `always`, `unless-stopped`; process-local supervisor, exponential backoff capped at 5 s, explicit stop/kill cancels restart; daemon resurrection on startup |
| `--rm` / auto-remove | Yes | **Yes** (conflicts with non-`no` restart policy) |
| Container update / rename / pause / unpause / restart command / wait CLI | Yes | **Partial**: native and API `pause`/`unpause`/`rename`/`restart`/`top`/`stats`/`wait`; no `update`; running-container rename uses a temporary alias |
| `cp`, `commit`, `diff`, `export`, `import` | Yes | **Yes**: native CLI and Docker API (`/containers/{id}/archive`, `/changes`, `/export`, `/commit`, `/images/create` import); running-container commit snapshots the merged rootfs |
| Labels and basic filters | Yes, rich filters | **Partial**: container labels and filters `name`, `id`, `status`, `label`, `ancestor`; event label filters |
| Healthchecks | Yes (`CMD`, `CMD-SHELL`, interval/timeout/retries/start period) | **Yes**: host-side monitor loop, `starting`/`healthy`/`unhealthy`, health events, Docker API `Healthcheck`; `CMD-SHELL` still needs a shell in the image |
| Container inspect fields | Full Docker schema | **Partial**: practical subset (state, image, config, mounts, networks, health, labels, HostConfig memory/swap/cpu-shares/cpuset/pids/blkio/security-opt); many Docker fields remain placeholders |
| Events | Daemon event stream; CLI `docker events` | **Partial**: append-only `events.jsonl`, `GET /events`, and native `husk events` with filters/`since`/`until`/follow |
| Logs follow | Yes | **Yes**: `logs -f` tails output; TTY attach logs are not rotated |
| Exec/attach resize | Yes | **Yes** for pty endpoints (`/containers/{id}/resize`, `/exec/{id}/resize`, native pty handling) |

## Isolation, security, and resources

| Feature | Docker | husk |
|---|---|---|
| Namespaces | mount/UTS/IPC/PID/net/user | **Yes** (rootless user namespace with subuid/subgid mapping) |
| Rootless execution | Rootless Docker (RootlessKit + daemon in userns) | **Yes**: native CLI and rootless containers; needs `uidmap` + `/etc/subuid`/`/etc/subgid`; on Ubuntu 24.04+ requires the provided AppArmor userns profile or root |
| Capabilities | Configurable add/drop/bounding, privileged mode | **Fixed policy**: all workload capabilities dropped (empty bounds/permitted/effective); no `--cap-add`/`--privileged` |
| Seccomp | Default profile + custom profiles | **Partial**: built-in x86-64 deny list plus `--security-opt seccomp=unconfined` and Docker-style JSON profiles (`defaultAction`/`syscalls` actions compiled to BPF); no AppArmor/SELinux |
| AppArmor/SELinux | Profiles/labels | **No** per-container MAC profiles; the included AppArmor profile only permits unprivileged userns creation |
| `no_new_privs` | Optional/commonly used | **Yes** for the workload |
| Read-only rootfs / tmpfs | Yes | **Yes** (`--read-only`, `--tmpfs`) |
| Cgroup v2 limits | Rich (CPU/memory/pids/io/device/swap/cpuset) | **Partial**: memory (`--memory`), memory swap (`--memory-swap`), CPU quota/shares (`--cpus`, `--cpu-shares`), cpuset (`--cpuset-cpus`/`--cpuset-mems`), pids (`--pids-limit`), io weight (`--blkio-weight`); no device/io.max; rootless needs delegated systemd user controllers |
| PID 1 / init behavior | Container process or Docker `--init` helper | Blood PID 1 init reaps children and forwards signals; workload is PID 2 and drops privileges/seccomp before exec |
| User namespace sharing | Configurable/remapped | All rootless bridge containers (default/custom) share the hub user namespace (same-network trust domain); rootless `none`/`host` still use per-container userns |
| Hardening boundary | Mature; hardened configs available | **Not yet hardened for hostile multi-tenant workloads**; bpack image/build engine is also not a hardened boundary for untrusted Dockerfiles/images |

## Storage and mounts

| Feature | Docker | husk |
|---|---|---|
| Overlay rootfs | Yes (overlay2 and other drivers) | **Yes** (overlayfs with xattr probe; automatic extract fallback; `HUSK_ROOTFS=extract`) |
| Persistent writable layer across stop/start | Yes | **Yes** (per-container `upper/`, `work/`); changing config/image requires a new container |
| Bind mounts | Yes, propagation modes, SELinux labels | **Partial**: host bind paths, read-only option; no propagation modes, SELinux labels, or rootless ownership translation |
| Named volumes | Yes | **Yes**: create/list/inspect/remove, mounted as persistent directories under `$HUSK_HOME/volumes`; no drivers |
| Anonymous volumes / image-defined VOLUME population | Yes | **Partial**: `-v /path` and image `VOLUME` declarations create per-container anonymous volume directories, populated from the image and cleaned up when the container is removed |
| Volume drivers / plugins | Yes | **No** (local directories only) |
| tmpfs | Yes | **Yes** (`--tmpfs DIR`) |
| Read-only mounts | Yes | **Yes** (`:ro`, `readonly`) |
| `docker cp` / archive API (`/containers/{id}/archive`) | Yes | **Yes**: native `husk cp` and daemon GET/PUT archive endpoints with path-stat header |
| Storage cleanup / pruning | `docker system prune`, volume prune, image prune | **Partial**: native image `prune [--dry-run]`, `rm`, volume `rm`, network cleanup; no automatic pruning of rotated logs |

## Networking

| Feature | Docker | husk |
|---|---|---|
| `none` | Yes | **Yes** (rootless default) |
| `host` | Yes | **Yes** (works rootlessly) |
| Default rootful bridge | Yes | **Yes**: `husk0` `10.88.0.0/16`, gateway `.1`, veth/rtnetlink setup, NAT/forward rules, port publishing |
| Default rootless bridge | Yes | **Yes**: hub bridge `10.88.0.0/16` for container-to-container switching plus per-container `pasta` (preferred)/`slirp4netns` on `eth1`/`tap0` with `10.0.2.100/24`, gateway `10.0.2.2`, DNS `10.0.2.3`; explicit `--network bridge` (default rootless remains `none`) |
| Port publishing `-p` TCP/UDP | Yes, IPv4/IPv6, host IP binding | **Partial**: TCP/UDP `[HOST_IP:]HOST:CONTAINER`; rootful IPv4 DNAT/FORWARD/nftables or rootless helper `-t`/`-u`/`add_hostfwd`; IPv4 host binding everywhere, bracketed IPv6 host binding with rootless `pasta` only |
| Custom networks (rootful) | Yes, many drivers | **Partial**: `husk<id8>` bridge, IPv4 `/16` or `/24`, gateway, IPAM, per-network NAT/forward rules, labels |
| Custom networks (rootless) | Yes via rootless daemon/hub | **Partial**: persistent rootless hub user+network namespace, per-network bridge `husk<id8>`, unique subnet IPs, direct container-to-container veth switching, plus per-container `pasta`/`slirp4netns` on `eth1`/`tap0` for outbound/DNS/ports; default `bridge` uses the same hub bridge (`10.88.0.0/16`) |
| Rootless default bridge container-to-container switching | Yes in rootless Docker | **Yes**: default rootless `bridge` and custom networks share the rootless hub L2 bridge (`10.88.0.0/16`), with a per-container helper on a second interface for outbound/DNS/ports |
| Network connect/disconnect on running container | Yes | **Partial**: attaches/detaches secondary `eth2+` veth endpoints live for rootful and rootless bridge containers (IPAM/IPv6, hosts, inspect, restart replay); rootless non-bridge and primary-network detach remain metadata-only |
| Embedded DNS / service discovery | Yes | **Partial**: bridge containers run an embedded `127.0.0.11:53` DNS proxy resolving container names/hostnames (IPv4/IPv6) from the synced bind-mounted `/etc/hosts`, forwarding other lookups to helper/host upstream resolvers; no network aliases or DNS cache/negative TTL parity |
| IPv6 | Yes | **Partial**: derived ULA `/64` bridge addressing, container-to-container IPv6 switching, helper IPv6 outbound/DNS (`pasta` and `slirp4netns`), IPv6 host publish via rootless `pasta`; no rootful IPv6 NAT/publish or IPv6 netfilter rules |
| Network drivers | bridge, host, overlay, macvlan, ipvlan, none, plugins | **Limited** to bridge/host/none/custom bridge semantics |
| Network rule implementation | iptables/nftables/BPF/plugins | Rootful: in-Blood rtnetlink setup, in-Blood nftables netlink batch mutation on nft backend, `iptables`/`iptables-restore` fallback on legacy backend; rootless: `pasta`/`slirp4netns` plus Blood rtnetlink/hub |
| Cross-network isolation | Yes | **Yes**: per-network bridges in rootful or hub netns rootless; same rootless custom network shares hub user namespace |
| Network cleanup | Automatic/prune | Rootful: per-container veth/port rules removed automatically; base rules left until `husk network cleanup`; rootless hub/bridges idle-exit with hub, per-container helpers stop with container |

## Docker CLI, Engine API, and Compose compatibility

| Surface | Docker | husk |
|---|---|---|
| API transport | Unix socket, TCP/TLS | Unix socket only; systemd socket activation; advertises API `1.45` |
| `/_ping`, `/version`, `/info` | Yes | **Yes** (compact/fixed metadata) |
| Images API | Full | **Partial**: list/inspect/delete, pull, save/load, push, import, legacy build; no search/export/system prune/distribution |
| Containers API | Full | **Partial**: create/start/stop/kill/remove/list/inspect/logs/wait/attach/exec/resize/pause/unpause/restart/rename/top/stats/changes/export/archive/commit; no prune |
| Volumes API | Full | **Yes** for list/create/inspect/remove used by basic CLI/Compose; no prune/driver options |
| Networks API | Full | **Partial**: list/inspect/create/connect/disconnect/rm/prune with labels/IPAM metadata and built-in networks; live connect/disconnect for rootful and rootless bridge containers |
| Exec API | Full | **Partial**: exec create/start/inspect/resize, TTY/stdin/detached |
| Events API | Full | **Partial**: `GET /events` streaming, filters (`type`, `event`/`action`, `container`, `image`, `volume`, `label`), `since`/`until` |
| `/grpc` + `/session` BuildKit flow | Full BuildKit | **Local compatibility shim** for Docker CLI 29 default `docker build` with filesync/upload session support, exporters, push, remote HTTP(S)/git contexts, and coarse status vertex progress |
| `docker compose` | Full Compose CLI | **Partial**: stock `docker compose up -d`, `ps`, `down` works for simple stacks (services, custom network, labels, healthchecks) when a rootless network helper is available or rootful; not full Compose feature parity |
| Docker CLI commands outside the subset | All | **No** for e.g. `context`, `system`, `service`, `stack`, `swarm`, `plugin`, full `buildx`; many common commands (`push`, `pull`, `login`, `search`, `stats`, `top`, `pause`, `cp`, `commit`, `export`, `import`, `rename`) are native |

## Deploy, orchestration, and proxy

| Feature | Docker | husk |
|---|---|---|
| Native single-host app deploy | Docker Compose / Swarm services | **Yes**: `deploy apply -f FILE` with JSON app spec, replicas, health-gated rolling replacement, old containers kept on failed rollout, state under `$HUSK_HOME/apps`; fixed host ports where specified |
| Multi-host orchestration | Swarm / Kubernetes | **No** |
| Built-in reverse proxy | No (separate Traefik/nginx/etc.) | **Yes**: `husk proxy` routes by `Host` to labeled running/healthy containers, round-robin, HTTP, TLS 1.3 via vendored `pkg/tls`, `/_husk` dashboard |
| Secrets/configs/service discovery | Swarm/Compose/Kubernetes | **No** native secrets/config objects or service DNS |
| Health-gated routing | Via external orchestrator | **Yes**: proxy only routes running/healthy containers according to health state |

## Observability and operations

| Feature | Docker | husk |
|---|---|---|
| Container logs | Drivers (`json-file`, `journald`, `fluentd`, ...), rotation | **Partial**: `json-file`/`local` file rotation with max-size/max-file and `none` discard; foreground inherits stdio; external log drivers/plugins unsupported |
| Metrics / stats / top | `docker stats`, `docker top`, API stats | **Partial**: native `stats`/`top`, `/containers/{id}/stats` + `/top`, and daemon `/metrics` Prometheus text (state gauges + info); no disk/network accounting or full metrics parity |
| Events | Rich event stream | **Partial**: container/image/volume/network events in `events.jsonl` and `/events` |
| Health | Healthchecks + inspect/events | **Yes**: health state, logs, events; host-side check loop |
| System diagnostics | `docker info`, `docker system df`, events, logs | **Partial**: `version`/`info`/`ps`/`inspect`/logs and `/metrics`; no disk usage |
| Systemd integration | Service units/packages | User service + socket activation script included |
| Debugging/observability of builds | BuildKit progress, logs, exporters | **Partial**: native build prints engine output; CLI build shim returns success/failure errors, `-q` image ID, and a coarse `husk build` status vertex; no per-step BuildKit progress |

## Performance and maturity

- **Performance-oriented design:** native CLI has no daemon hop; namespace/network setup uses direct Blood syscalls/rtnetlink; rootful rule changes batch through `iptables-restore`; startup/stop polling is tightened to 200 µs; detached logs use a rotating relay process; benchmark suites (`scripts/bench.py`, `scripts/bench-extended.py`, and `scripts/bench-compare.py`) exist.
- **Maturity gap:** Docker has years of hardening, broad hardware/architecture support, ecosystem plugins, Compose/Swarm features, and production multi-tenant isolation. `husk` is an early single-host Linux x86-64 implementation (`0.1.0`) with focused integration coverage.

### Measured comparison on the development host

`scripts/bench-compare.py` runs the same scratch-image CLI/lifecycle operations
against both runtimes, warming each image/cache first. The table below is a
single run on the development host: Linux x86-64, ext4 work dir, `husk
0.1.0` rootless static binary vs Docker Engine/CLI `29.10.2` in **rootless**
mode (RootlessKit, `pasta`; rootful system Docker was not accessible to this
unprivileged user), `--network none` for both, service workload `/sleepd`
handles `SIGTERM` so stop timing is a normal graceful stop, 10 timed runs after
2 warmups, wall-clock milliseconds including CLI process and API/daemon
round-trip (image build and daemon startup excluded). Lower is better; speedup
is `docker_ms / husk_ms`, so `>1` means husk was faster in this setup.

| Operation | husk mean (ms) | Docker rootless mean (ms) | Speedup |
|---|---:|---:|---:|
| `ps` | 1.131 | 16.102 | 14.24x |
| `create` + `rm` | 9.286 | 63.430 | 6.83x |
| `run` ephemeral (`/hello`) | 26.268 | 180.536 | 6.87x |
| `exec` (running container) | 2.239 | 52.378 | 23.39x |
| `stop` + `start` | 18.477 | 165.343 | 8.95x |
| `stop` + `rm` + `run -d` | 26.473 | 215.695 | 8.15x |
| `images` | 1.102 | 18.570 | 16.85x |

Caveats: results are machine-specific and measure CLI/lifecycle latency only,
not image build time, network throughput/latency, runtime CPU/memory overhead,
or concurrency. Rootless Docker adds RootlessKit/containerd/runc overhead that
a rootful Docker daemon would not have, so these numbers should not be
generalized as `husk` vs rootful Docker. Reproduce with:

```sh
python3 scripts/bench-compare.py --bin target/husk --runs 10 --warmup 2     --json target/bench-docker.json
# optional: --docker-host unix:///path/to/sock to use an existing daemon,
# --docker-rootless to force an isolated rootless daemon, --network bridge
```

## When to choose which

Choose **husk** for:
- lightweight single-host Linux x86-64 container runs from OCI/Docker images;
- native CLI operation without a daemon or containerd/runc stack;
- rootless-first workloads using `pasta`/`slirp4netns` and subuid/subgid mappings;
- simple Docker CLI / Compose compatibility and a small state footprint;
- built-in health-gated rolling deploys and an HTTP/TLS host proxy.

Choose **Docker** for:
- full Docker CLI/Engine API and Compose/Swarm compatibility;
- advanced BuildKit builds (cache mounts, secrets, SSH, exporters, multi-platform);
- rich network/storage/security drivers, embedded DNS, full IPv6 NAT/publish parity;
- plugins, remote daemon API, multi-user/multi-tenant hardening, and broad platform support.

## Source-of-truth references

- Native CLI/options/lifecycle: `README.md`, `apps/husk/main.blood`
- Runtime/launcher/namespaces: `lib/runtime/`
- Rootless networking hub: `lib/runtime/hub.blood`, `apps/husk/network.blood`
- in-Blood nftables netlink mutation + probes: `lib/runtime/nft.blood`
- Docker API daemon/CLI shim: `apps/husk/daemon.blood`, `apps/husk/buildkit.blood`
- Integration coverage: `scripts/integration.sh`, `scripts/integration-rootless.sh`, `scripts/integration-docker.sh`, `scripts/integration-deploy.sh`
