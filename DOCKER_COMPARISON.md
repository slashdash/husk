# husk vs Docker

Capability map for `husk` `0.1.0` (Linux x86-64) against single-host Docker Engine/CLI. This is not a Docker parity claim: `husk` is a native Blood-written runtime with an optional Docker-compatible Unix-socket daemon. `husk` is independent and not affiliated with or endorsed by Docker, Inc., Anomaly, or the Blood project.

Legend: **Yes** = implemented and exercised; **Partial** = useful subset with caveats; **No** = not implemented.

## At a glance

| Area | Docker (single host) | husk |
|---|---|---|
| Architecture | `dockerd` → containerd/runc/crun, optional BuildKit | Native CLI/lifecycle; no containerd/runc/daemon required; optional Unix-socket daemon |
| Images | OCI/Docker store, registry client | **Yes**, via vendored bpack OCI store and registry client; local image/tag/remove/prune/save/load/import/export |
| Builds | Full Engine/BuildKit builder | **Partial**: bpack Dockerfile engine, legacy `/build`, and a local Docker CLI 29 BuildKit/buildx shim |
| Container lifecycle | Full Docker lifecycle | **Partial**: common lifecycle, restart policies, exec/attach/logs/health/labels/TTY, `cp`/`diff`/`commit` |
| Docker CLI / API | Full CLI and Engine API | **Partial**: Unix-socket API `1.45`, tested Docker CLI 29 subset, simple `docker compose up/ps/down` |
| Networking | Bridge/host/none/overlay/macvlan/ipvlan, rich DNS/NAT | **Partial**: none/host/bridge/custom bridge; rootful nftables/iptables; rootless hub + `pasta`/`slirp4netns`; embedded DNS/hosts; derived ULA IPv6 |
| Storage | Overlay2/drivers, bind/named/anonymous volumes, volume drivers | **Partial**: overlayfs with extract fallback, bind/named/anonymous volumes, tmpfs/read-only; no volume drivers |
| Isolation | Namespaces/cgroups, configurable capabilities, AppArmor/SELinux/seccomp profiles, userns | **Partial**: namespaces, rootless userns/subuid, fixed cap drop, deny-list or custom seccomp profile, read-only rootfs, cgroup v2 limits |
| Orchestration | Swarm, Compose, plugins/Kubernetes | **Partial native**: JSON rolling `deploy apply` and host-routed HTTP/TLS proxy; no Swarm/Kubernetes |
| Observability/ops | Drivers, events, stats, info, system prune | **Partial**: rotating `json-file`/`local`/`none` logs, events, stats/top, health, `/metrics`; no external log drivers or disk usage |
| Platform/maturity | Multi-OS/arch, production multi-tenant engine | Linux x86-64 only; early single-host runtime; not hardened for hostile multi-tenancy |

## Capabilities and gaps

- **Native operation:** no background daemon for `husk run/create/exec/logs/...`; container supervisors run per container. State is JSON/OCI under `$HUSK_HOME` and `$BPACK_STORE`; no Docker contexts/plugins/daemon.json.
- **CLI coverage:** common native commands (`run/create/start/stop/restart/pause/unpause/kill/rm/ps/logs/exec/attach/inspect/events/stats/top/rename/cp/diff/commit/export/import/save/load/pull/push/login/logout/search/images/tag/rmi/prune/build/volume/network/deploy/proxy/daemon`) are implemented. Not implemented: Docker contexts, `system`, Swarm, stacks, plugins, full Compose feature set, `update`, and many `buildx`/advanced API fields.
- **Docker Engine API:** Unix socket only (no TCP/TLS), API `1.45`. Covered: ping/version/info; image pull/push/save/load/import/build/search/list/inspect/delete; container lifecycle/attach/exec/resize/logs/wait/archive/commit/export/changes/top/stats/health; volumes; networks; events; `/_ping`; Prometheus `/metrics`. Many response fields remain placeholders; some prune endpoints and filters are limited.
- **Builds:** bpack supports multi-stage builds, base images, ARGs/platform args, heredocs, cache mounts, and `RUN --network=none`. The BuildKit shim supports filesync/upload contexts, HTTP(S) tar/gzip and host-git contexts, stdin Dockerfile/tar, OCI/local/tar exporters, push, and coarse progress. No zip/tar.xz remote contexts, BuildKit cache/secret/SSH mounts, real per-step progress, full frontend/worker capability RPCs, or multi-platform output; stock CLI remote builds need `--policy disabled=true`. `RUN` needs an amd64 build stage.
- **Networking:** rootful `bridge` uses `husk0` (`10.88.0.0/16`), in-Blood rtnetlink, in-Blood nftables mutation (`ip husk` table) or batched `iptables-restore` fallback. Rootless bridge requires `pasta` or `slirp4netns`, uses a shared hub bridge for container switching plus a per-container helper for outbound/DNS/ports, and shares the hub user namespace across bridge containers. Custom bridges use `husk<id8>`; live connect/disconnect works for bridge containers but remains metadata-only for rootless non-bridge and primary detach. Embedded `127.0.0.11` DNS/hosts sync is available without aliases. IPv6 host publishing requires rootless `pasta`; rootful IPv6 has local bridge connectivity only.
- **Security/resources:** namespaces, rootless subuid mappings, capability drop (no `--cap-add`/`--privileged`), `no_new_privs`, locked securebits, seccomp default or validated JSON profile, read-only rootfs/tmpfs, Prometheus metrics, and cgroup v2 memory/swap/CPU/cpuset/pids/blkio controls. No per-container AppArmor/SELinux, device/`io.max` limits, or `/sys` masking. Rootless cgroup limits require delegated systemd user controllers.
- **Storage:** overlayfs with extract fallback; bind mounts (`nosuid,nodev`, optional read-only); persistent named volumes; per-container anonymous volumes from `-v /path` or image `VOLUME` (empty, removed with container). No volume drivers, bind propagation, SELinux relabeling, or image-content seeding into new volumes. Rootless named volumes are `0777`.
- **Operations:** restart policies are process-local with exponential backoff capped at 5s; explicit stop cancels restart. Events use append-only `events.jsonl` with filters/`since`/`until`; detached non-TTY logs rotate (default 10 MiB `.1`); TTY attach logs do not rotate. Health monitors are host-side loops. The proxy/daemon cap headers and bodies and reject ambiguous HTTP framing.

## Measured comparison

`scripts/bench-compare.py` runs the same scratch-image CLI/lifecycle operations against both runtimes after warming caches. Reference run on the development host: `husk` `0.1.0` rootless static binary vs rootless Docker `29.10.2` (RootlessKit + `pasta`), `--network none`, 10 timed runs after 2 warmups, wall-clock milliseconds. Lower is better.

| Operation | husk mean (ms) | Docker rootless mean (ms) | Speedup |
|---|---:|---:|---:|
| `ps` | 1.13 | 16.10 | 14.24× |
| `create` + `rm` | 9.29 | 63.43 | 6.83× |
| `run` ephemeral (`/hello`) | 26.27 | 180.54 | 6.87× |
| `exec` (running container) | 2.24 | 52.38 | 23.39× |
| `stop` + `start` | 18.48 | 165.34 | 8.95× |
| `stop` + `rm` + `run -d` | 26.47 | 215.70 | 8.15× |
| `images` | 1.10 | 18.57 | 16.85× |

These are machine-specific CLI/lifecycle timings, not image build, network throughput, CPU/memory, or concurrency measurements. Rootless Docker includes RootlessKit/containerd/runc overhead that rootful Docker would avoid. `scripts/bench.py`, `bench-extended.py`, `bench-state.py`, `bench-proxy.py`, and `bench-compare.py` provide repeatable measurements.

```sh
python3 scripts/bench-compare.py --bin target/husk --runs 10 --warmup 2 \
    --json target/bench-docker.json
# Options: --docker-host unix:///path/to/sock, --docker-rootless, --network bridge
```

## When to choose which

- **Choose husk** for lightweight single-host Linux x86-64 containers without daemon/containerd/runc, rootless-first execution with `pasta`/`slirp4netns`, a small state footprint, native rolling deploys, and a built-in HTTP/TLS proxy.
- **Choose Docker** for full Engine API/CLI and Compose/Swarm compatibility, advanced BuildKit builds, rich network/storage/security drivers, plugins, remote multi-user daemons, multi-tenant hardening, and broad platform support.

See [`README.md`](README.md) for CLI/API details, [`AGENTS.md`](AGENTS.md) for development invariants, and `apps/husk/`, `lib/runtime/`, and `scripts/` for source and integration coverage.
