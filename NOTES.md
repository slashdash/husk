# Notes / TODO

## Security and performance review follow-up

- Baseline `81de7de` vs this pass, five-run local means (`bench-state.py`):
  with 48 bridge peers, create/remove fell from 68.43 to 15.44 ms on bridge
  and 68.93 to 9.78 ms on `none`. A 64 MiB log took 30.39 → 6.10 ms
  (68,184 → 3,060 KiB peak RSS); filtering 25k events took 36.95 → 9.34 ms.
  `bench-proxy.py` sampled 36,068 → 3,320 KiB before backend EOF. These
  are host-specific observations; the final run overlapped integration tests.
- Repeat the full native, extended and rootless Docker benchmark matrix and
  all integrations together after the final HTTP changes. The final targeted
  Docker CLI and deploy/proxy integrations passed. Live rootful testing needs
  sudo; the standalone bpack worker test needs user namespace permission.
- Rootless bridge workloads still share the hub user namespace. Review
  per-container isolation, concurrent rootfs changes during path checks,
  daemon/proxy connection limits and blocking writes. Keep daemon access
  restricted: remote Git still runs on the host and builds can use local paths.

## Rootless networking: pasta (passt) / slirp4netns

Implemented:

- Rootless `--network bridge` uses `pasta` from `passt` when present in `PATH`,
  falling back to `slirp4netns`; if neither exists, create fails with an install
  hint. `none` and `host` are unchanged.
- The launcher creates a bare network namespace and gates the workload behind
  `network.ready` until the supervisor starts the helper against container PID 1.
- Default rootless addressing: container `10.0.2.100/24`, gateway `10.0.2.2`
  (mapped to host loopback for outbound-to-host), helper DNS `10.0.2.3`. Bridge
  containers get embedded DNS `127.0.0.11` in `/etc/resolv.conf`; the proxy
  answers names from the synced bind-mounted `/etc/hosts` and forwards other
  queries to the helper DNS (rootless) or non-loopback host resolvers (rootful).
- Rootless custom networks: a persistent per-user hub process
  (`lib/runtime/hub.blood`) owns a shared user namespace plus an L2 network
  namespace with per-network bridges (`husk<id8>`). Containers receive unique
  IPs from the network subnet on a veth (`eth0`) attached to the bridge and
  can reach each other directly; per-container `pasta`/`slirp4netns` runs on a
  second interface (`eth1`/`tap0`) with default `10.0.2.0/24` addressing for
  outbound, DNS, and published ports. The hub idle-exits after the last
  container stops. Containers on a rootless custom network share the hub user
  namespace (same-network trust domain); default rootless `bridge` uses the
  same hub bridge (`10.88.0.0/16`) plus helper on `eth1`/`tap0`.
- `pasta --config-net --dns-forward 10.0.2.3`: explicit `-t`/`-u` port rules
  from `-p HOST:CONTAINER[/tcp|udp]`, with `none` defaults when no ports are
  published; bracketed IPv6 host addresses (`[::1]:HOST:CONTAINER`) map to
  pasta's `ADDR/SPEC` syntax.
- `slirp4netns --configure` fallback with its API socket used for `add_hostfwd`
  (IPv4 host binding only; IPv6 host binding returns an explicit error).
- Rootless IPv6: network and container IPv6 ULA addresses are derived from the
  IPv4 subnet (`10.a.b.c/16|24` -> `fd00:a:b:c::/64`, gateway `::1`), assigned
  over rtnetlink on `eth0` and the hub bridge. `pasta` configures
  `fd00:2::100/64` + gateway `fd00:2::2` + DNS `fd00:2::3`; `slirp4netns`
  enables IPv6 and the launcher adds `fd00::100/64` + gateway `fd00::2` on
  `tap0` (DNS `fd00::3`). Only enabled when the host has IPv6 available.
- Helper PID tracked in `network.pid` (log in `network.log`), stopped and
  cleaned up with `network.ready`/`slirp.sock` when the container exits.
- Verified rootless port publishing inbound, outbound via gateway, DNS
  forwarding, and cleanup against both helpers using unpacked Ubuntu packages
  in `target/test-tools/` (not committed; install `passt`/`slirp4netns` on the
  host for normal use).

Validated helpers: Ubuntu `passt` `0.0~git20260728` (provides `pasta`) and
`slirp4netns` 1.3.3, via unpacked packages in `target/test-tools/`; README
prerequisites document Debian/Ubuntu and Fedora/RHEL package names.

Still to check out later:

- Consider `pasta` options for tighter isolation (seccomp/sandboxing); currently
  helper is a normal host process running as the invoking user. Live
  attach/detach for rootless non-bridge or primary endpoints remain open.
- Rootless bridge containers (default and custom networks) share the hub user
  namespace; consider a child userns per container if stronger mutual isolation
  is needed.
- Rootless default `bridge` now also uses the persistent hub: containers get
  unique `10.88.0.0/16` addresses on a shared hub bridge (`eth0` veth) for
  container-to-container switching, while the per-container `pasta`/
  `slirp4netns` helper runs on `eth1`/`tap0` for outbound, DNS, and ports.
  Foreground/detached stdio is passed to the hub launcher via `SCM_RIGHTS`.
- Rootful nftables rule mutation now uses the in-Blood netlink backend when
  iptables reports the `nf_tables` backend: a private `ip husk` table with
  `nat_postrouting`/`nat_prerouting`/`nat_output`/`filter_forward` base chains
  holds bridge NAT/forward and published-port rules added/removed with atomic
  batched `NEWRULE`/`DELRULE` messages. Rule comments are stored as rule
  userdata and handles are discovered from a `GETRULE` dump. Legacy iptables
  and fallback paths remain. `husk network nft-selftest` exercises table,
  chain, rule add/verify/delete live inside a fresh user+network namespace.
- Longer term / only if profiling justifies it: a Blood user-mode network
  backend or privileged helper (`lxc-user-nic` style).
