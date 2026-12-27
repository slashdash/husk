# AGENTS.md

## Project shape
- Blood 0.0.25 workspace (`workspace.blood`). CLI/lifecycle/daemon: `apps/husk/`; runtime namespace/launcher/init: `lib/runtime/`.
- Reuse vendored `lib/bpack`/`lib/oci` from `anomalyco/bpack` for image, OCI, and build logic; `pkg/` is copied from Blood 0.0.25. Keep local patches compatible with Blood 0.0.25.
- `README.md` is the concise user/API/CLI reference; `DOCKER_COMPARISON.md` tracks Docker feature gaps; `NOTES.md` tracks open hardening/network follow-ups. Keep them current when behavior changes. `LICENSE` covers husk, `LICENSE.bpack`/`LICENSE.blood` cover vendored code, and `THIRD-PARTY-NOTICES.md` records attribution. `assets/` holds branding; `artifacts/` is ignored review output and must not be committed.

## Build and verify
```sh
export PATH="$HOME/.blood/bin:$HOME/.local/bin:$PATH"
export BLOOD_CC="$HOME/.local/bin/blood-clang"   # scripts use CC, else BLOOD_CC, else clang
blood check
blood lint runtime husk
blood test lib/runtime/*_tests.blood lib/bpack/run_image_tests.blood apps/husk/*_tests.blood
blood test lib/bpack/{dockerfile,engine,store,manifest}_tests.blood lib/oci/oci_tests.blood
./scripts/build-static.sh        # static binary at target/husk
blood build husk.main -o husk    # quick dev binary
python3 scripts/bench.py --bin target/husk --runs 5
python3 scripts/bench-extended.py --bin target/husk --runs 3 --warmup 1 --containers 8 --large-mb 64
python3 scripts/bench-state.py --bin target/husk
python3 scripts/bench-proxy.py --bin target/husk
python3 scripts/bench-compare.py --bin target/husk --runs 10 --warmup 2
```
- Focus a test with `blood test <file> -k <text>`. Required order: `blood check` → `blood lint runtime husk` → unit tests → integration tests.

## Integration prerequisites
- `scripts/integration-rootless.sh target/husk`: ordinary user; needs `uidmap` + `/etc/subuid`/`/etc/subgid`; Ubuntu 24.04+ needs `sudo ./scripts/install-userns-profile.sh target/husk` (path is baked into `/etc/apparmor.d/husk`; re-run if the binary path changes).
- `scripts/integration-docker.sh target/husk`: stock `docker` CLI; temp daemon tests Docker CLI 29 BuildKit/buildx shim, legacy `DOCKER_BUILDKIT=0` `/build`, API flows, and Compose when available.
- `scripts/integration.sh target/husk`: rootful test (needs sudo; exit `77` = namespaces blocked). `scripts/integration-nft.sh` exercises in-Blood nftables live in a user+network namespace; `scripts/integration-native.sh`, `scripts/integration-push.sh`, and `scripts/integration-deploy.sh` cover native lifecycle/fs, push/ranged pull, and deploy/proxy/TLS.
- Rootless integrations need `pasta`/`slirp4netns` in `PATH` for bridge/port tests. Optional unpacked helpers live in untracked `target/test-tools/`; prepend `target/test-tools/usr/bin` or `target/test-tools/slirp-bin` to `PATH`.
- `blood test lib/bpack/worker_tests.blood` can fail with `cannot map build user: errno 1` when unprivileged user namespaces are restricted for the test runner; that is a host restriction, not a build bug.
- Test work dirs live under `target/` (not `/tmp`, which may be tmpfs) so overlayfs is exercised. Set `HUSK_ROOTFS=extract` to force the extracted fallback.

## Runtime invariants

### Filesystem, descriptors, and bounds
- `std.sys.Fs.write` is atomic temp+rename; never use it for `/proc` or cgroupfs. Use `runtime.write_control` or direct `open`/`write_all`.
- Raw sockets take `SOCK_CLOEXEC`; launcher calls `close_range` before container setup/exec. Forked supervisors, TTY relays, log relays, and build/registry/`RUN` workers must close inherited descriptors/locks (`close_inherited_fds`, `close_inherited_except`, `close_extra_fds`). Log/health outputs use `O_NOFOLLOW`.
- Keep bounded/no-follow reads everywhere (`read_text_bounded*`, `read_regular_bounded_nofollow`): state/config/network/health ≤ 4 MiB, Dockerfile ≤ 16 MiB, security-opt files ≤ 1 MiB before chroot; daemon headers 64 KiB/256 lines and body 256 MiB (`HUSK_MAX_REQUEST_BYTES`); proxy headers 64 KiB/128 lines and Content-Length-only bodies 8 MiB; reject ambiguous HTTP framing and enforce header/body timeouts. Proxy responses stream in 16 KiB chunks for both HTTP and TLS; never buffer whole backend responses.
- bpack limits live in `lib/bpack/oci.blood` (`MAX_LAYER_BYTES`, `MAX_LAYERS`, `MAX_METADATA_BYTES`, `MAX_CONFIG_BYTES`, `MAX_LAYER_ENTRIES`, `MAX_TREE_*`). Do not raise limits without preserving streaming/bounded reads. Build/extract paths reject duplicate normalized paths, traversal, and symlink parents; archives cap at 200k build-context entries and strip setuid/setgid bits.
- Keep image/blob paths streamed: `image_archive` load scans offsets and imports referenced blobs through a temp workspace with incremental SHA-256; save streams layers in 64 KiB chunks; `bpack` blob verify/copy/export, layer unpack/pack, build-context writes, and registry push use bounded chunks. Pull uses ranged 4 MiB GETs when available and a bounded fallback otherwise. Do not reintroduce whole-layer reads.
- `events.jsonl` is appended through direct fd/`write_all` in `events.blood`; never replace with atomic whole-file writes. Logs/events share 64 KiB bounded tails (`tail.blood`) with inode-aware rotation/truncation detection; event records cap at 8 MiB.
- Detached non-TTY logs rotate `.1`..`.N` (`log_driver` `json-file`/`local`/`none`, `log_max_files` 1..1000); `none` uses `/dev/null`, and `logs prune` removes backups. Append descriptors are validated (`O_NOFOLLOW`/`O_APPEND`/`O_CLOEXEC`, regular file, single link) on open/rotation; if rotation fails the relay drains without growing the full file. Bridge host sync files are rewritten **in place** to preserve running bind-mount inodes.

### Sandbox, process identity, and lifecycle
- Root and bind mounts are remounted `MS_NOSUID|MS_NODEV`; `--read-only` remounts root read-only. Workloads run with empty capability sets, `no_new_privs`, and locked `SECBIT_NOROOT|SECBIT_NOROOT_LOCKED`. Preserve this in `enter_root`/`exec_stage`.
- `container_ready_file` is written only after `init_process` installs its signal mask/signalfd (PID-namespace init ignores default-action signals before handlers exist). Running state is published early for TTY resize; stop/kill wait for the ready marker. Keep this ordering.
- Process identity pins PID + `/proc/<pid>/stat` start time + boot ID (`ProcessId`; state stores `pid_start`/`pid_boot`). Public pidfiles stay plain PID; identity lives in `.proc` sidecars. Write pidfiles/ready markers with direct open/write (`write_process_id_file`/`write_ready_marker`), signal only through `signal_process_id` (pidfd) or owned unreaped children, and verify liveness with `process_alive_id`. Never raw-kill a PID read from state.
- Seccomp: `lib/runtime/syscalls.blood` is generated from x86-64 `asm/unistd_64.h`; `sandbox.blood` compiles actions to BPF (max 4096 instructions). `Launch.seccomp_profile` is `""` (default deny list), `"unconfined"`, or validated raw JSON at create time.
- Rootless cgroups use delegated systemd user hierarchy `/sys/fs/cgroup/user.slice/user-UID.slice/user@UID.service/husk` (override `HUSK_CGROUP_ROOT`); rootful uses `/sys/fs/cgroup/husk`. Rootless requests fail clearly if delegation/controllers are unavailable; `io.weight` requires BFQ/delegated io. Extended limits parse in `parse_limits_ext`.
- Lifecycle: `create_lock` serializes creation; `container_lock` serializes start/stop/kill/rm. `container_supervisor_file` marks live supervisors; `reconcile_container`/`read_live_state` recover orphaned active states and kill only identity-verified processes, recording exit 255. `exec_in_io` waits for the ready marker before `setns`. Explicit stop/kill/rm writes `stopped` so restart policies do not revive containers; `--rm` and non-`no` restart policy conflict.
- Pause/unpause scans container processes by PID-namespace inode; stop/kill resume paused processes first. Renamed running containers use hidden aliases (`rename_aliases`) so supervisors still resolve; `list_containers` ignores symlinks and stop/rm clear aliases.
- `rootfs.blood` operations run in a forked private user+mount namespace, never mounting overlay in the host namespace; extract-layout diffs materialize base layers into a temp tree. Mount/runtime files and hidden mountpoints are ignored in diffs; commit streams via `bpack.commit_directory`.
- Anonymous volumes (`MountSpec.anonymous`, image `VOLUME`, `-v /path`) start empty and are removed by `remove_container`/`auto_remove_container` with volume events; named volumes are never auto-removed.
- Systemd user unit templates use `KillMode=process` so daemon restarts do not kill container supervisors. Health monitors are host-side loops; deploy/proxy state lives under `$HUSK_HOME/apps` and `$HUSK_HOME/networks`.

### Networking, DNS, and netfilter
- `sync_bridge_hosts` rewrites `$dir/hosts` in place (running bind mounts reference the inode); call it after every config membership change. `enter_root` bind-mounts it over `root/etc/hosts` when `Launch.hosts_file` is set.
- Embedded DNS (`lib/runtime/dns.blood`): bridge containers get `nameserver 127.0.0.11`; `init_process` forks the DNS proxy **after** forking the workload so workload PID stays 2. Proxy reads `/etc/hosts` per query, forwards other UDP queries to helper DNS (rootless) or non-loopback host resolvers (`HUSK_DNS_UPSTREAM` overrides), and binds `127.0.0.11:53` with `SO_REUSEADDR`/`SO_REUSEPORT`. `prepare_root` chmods `/etc/hosts` and `/etc/resolv.conf` to 0644.
- Rootless hub (`lib/runtime/hub.blood`) owns one user namespace plus L2 netns with bridges: default `bridge` uses `10.88.0.0/16`, custom networks use `husk<id8>`. Supervisor sends stdio descriptors via `SCM_RIGHTS` (`hub_send_launch`/`hub_recv_launch`); never reopen `/proc/<supervisor>/fd` inside the hub namespace. Per-container helper runs on `eth1`/`tap0`; hub shares its userns across rootless bridge containers and idle-exits (~1s).
- Live `network connect`/`disconnect` uses secondary endpoints (`eth2+`, `ba<id><slot>` veth, stored in `ContainerConfig.attachments`, replayed on start) via `HubNetOp` with netns fd over `SCM_RIGHTS` (rootless) or `attach_netns_link` (rootful). Rootless non-bridge and primary-network detach remain metadata-only; connecting a network to a host-networked container is rejected.
- Port maps preserve `PortMap.host_ip` across all backends: rootless `pasta` `ADDR/SPEC`, `slirp4netns` `host_addr` (IPv6 reject), rootful iptables `-d`, nft daddr match. IPv6 uses deterministic ULA `/64` derived from IPv4 subnet (`ipv6_bytes`/`add_addr6`/`add_default_route6`); `slirp4netns` `tap0` addressing is configured launcher-side.
- Rootful iptables creation/deletion batch via `iptables-restore --noflush` with per-rule fallback. On nft backends, `lib/runtime/nft.blood` performs in-Blood mutations on table `husk` (four base chains, userdata rule comments, big-endian numeric attrs, atomic `NFNL_MSG_BATCH_*` of `NEWTABLE`/`NEWCHAIN`/`NEWRULE`/`DELRULE`, `GETRULE` handle lookup), falling back to iptables-restore; `husk network nft-selftest` verifies live in a user+net namespace.

### BuildKit, registry, and CLI shim
- `apps/husk/buildkit.blood` serves `POST /grpc` (h2c/gRPC) + reversed `POST /session`; `buildkit_filesync.blood` runs the private daemon-scoped session control socket (0700 dir, 0600 socket, same-UID peer check) and speaks `moby.filesync.v1.FileSync/DiffCopy`, `moby.upload.v1.Upload/Pull`, and FileSend/DiffCopy capability. `buildkit_remote.blood` fetches HTTP(S) tar/gzip and clones git contexts with host `git` (supports `#ref:subdir`). Solve and transfer messages are capped (16 MiB packets, 2 GiB transfers, 200k entries).
- Real Docker CLI Solve wire fields: `ExporterDeprecated` field 3, old exporter attrs field 4, session field 5, `Frontend` field 6 (often empty), frontend attrs field 7, exporters field 13. Probe = no attrs/exporters/tags. `do_build` supports local store, `type=oci`, `type=local`, `type=tar`, `type=registry`/`image` push, and `--load` ignored; `bpack.materialize_image` materializes layers for local/tar exporters. Session control paths are `/tmp/husk-bk-<digest>/control.sock` and daemon-scoped. Remote contexts with stock CLI need `--policy disabled=true` because worker capability RPCs are absent; zip/xz archives are unsupported; progress is coarse `husk build` vertex status. Keep legacy `POST /build` (`DOCKER_BUILDKIT=0`) working.
- Registry auth/search in `auth_cli.blood` merges `auths` from configured auth file (`REGISTRY_AUTH_FILE`, `DOCKER_CONFIG`, `~/.docker/config.json`) and searches Docker Hub via vendored `http.ClientFetch`; keep local store tags stripped of any `http://` scheme.

### Known unimplemented areas
Do not treat these as regressions: BuildKit cache/secret/SSH mounts, zip/tar.xz remote contexts, real per-step BuildKit progress, BuildKit worker capability RPCs (remote stock CLI needs `--policy disabled=true`), live attach/detach for rootless non-bridge or primary endpoints, per-container userns isolation for rootless bridge containers, cgroup device/`io.max` limits, volume drivers, rootful IPv6 NAT/publishing, network aliases/full DNS parity, per-container AppArmor/SELinux, `--cap-add`, or `/sys` masking. Rootless default network is `none`; bridge uses rootful `husk0`/netfilter or rootless hub + `pasta`/`slirp4netns`.
