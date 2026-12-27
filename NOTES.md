# Notes and open follow-ups

Current gaps and review items; behavior and usage live in [`README.md`](README.md), implementation invariants in [`AGENTS.md`](AGENTS.md).

## Isolation and hardening
- Rootless bridge containers (default and custom networks) share the hub user namespace; evaluate per-container user namespaces if mutual isolation becomes a requirement.
- Rootless `pasta`/`slirp4netns` helpers run as the invoking host user; review helper sandbox options.
- Restrict daemon access to trusted clients: builds can use local paths, host Git, and remote URLs. Review concurrent rootfs path checks, daemon/proxy connection limits, and blocking-write behavior.
- bpack image/build handling and vendored `pkg/tls` are not hardened boundaries for hostile inputs.

## Networking
- Live network attach/detach is metadata-only for rootless non-bridge containers and primary-network detach; secondary endpoints on running bridge containers work live.
- Rootful IPv6 provides local bridge connectivity only; IPv6 host publishing requires rootless `pasta`.
- No network aliases, full DNS cache parity, volume/network plugins, or macvlan/overlay drivers. An in-Blood user-mode network backend remains a profiling-conditional idea.

## Storage and runtime
- No volume drivers, bind propagation modes, SELinux relabeling, or image-content seeding into new anonymous volumes; rootless named volumes use `0777`.
- No per-container AppArmor/SELinux profiles, `--cap-add`, device/`io.max` limits, or `/sys` masking. Rootless cgroup limits require delegated systemd user controllers.
- TTY attach logs do not rotate; attaching to an already-running TTY container replays logs rather than taking over its pty.
- BuildKit shim lacks cache/secret/SSH mounts, zip/xz remote contexts, real per-step progress, and worker capability RPCs.
- Rootful bridge/NAT base rules remain until `network cleanup`.

## Verification
- Re-run the full native, extended, state/proxy, and rootless-Docker benchmark matrix together with all integration suites after future HTTP or BuildKit changes.
- Live rootful testing (`scripts/integration.sh`) requires sudo; the standalone `lib/bpack/worker_tests.blood` case requires unprivileged user namespaces for the test runner.

## Rootless networking reference
- Helpers: `pasta` (`passt`, preferred) or `slirp4netns`. Verified locally with Ubuntu `passt` `0.0~git20260728` and `slirp4netns` 1.3.3; see README for package names.
- Default rootless network remains `none`; `--network bridge` uses the hub bridge plus helper on `eth1`/`tap0` for outbound, DNS, and published ports. Rootless custom networks use per-network hub bridges (`husk<id8>`); helpers clean up with containers, and the hub idle-exits after the last container stops.
