#!/usr/bin/env python3
"""Sample the proxy worker before the upstream finishes a 32 MiB response."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import tempfile

from bench_common import ROOT


def only_child(pid):
    child, = Path(f"/proc/{pid}/task/{pid}/children").read_text().split()
    return int(child)


def sample_rss(pid):
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        if line.startswith("VmHWM:"):
            return int(line.split()[1])
    raise RuntimeError("no VmHWM in /proc")


def transfer(client, upstream, pid):
    total = 0

    def receive():
        nonlocal total
        while data := client.recv(65536):
            total += len(data)

    header = b"HTTP/1.1 200 OK\r\nContent-Length: 33554433\r\nConnection: close\r\n\r\n"
    with ThreadPoolExecutor(max_workers=1) as pool:
        reader = pool.submit(receive)
        upstream.sendall(header)
        block = bytes(65536)
        for _ in range(512):
            upstream.sendall(block)
        peak = sample_rss(pid)
        streamed = total
        upstream.sendall(b"x")
        upstream.shutdown(socket.SHUT_WR)
        reader.result()
    if total != len(header) + 33554433:
        raise RuntimeError(f"unexpected byte count: {total}")
    return dict(peak_sample_kib=peak, delivered_before_end=streamed, total=total)


def measure(binary, home, backend):
    backend.bind(("127.0.0.1", 0))
    backend.listen()
    backend.settimeout(8)
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        addr = reservation.getsockname()
    # Only routing metadata is needed; no workload or network helper.
    state = home / "containers/test"
    state.mkdir(parents=True)
    labels = {"husk.proxy.host": "example.local",
              "husk.proxy.target": "127.0.0.1:%d" % backend.getsockname()[1]}
    (state / "config.json").write_text(json.dumps(dict(name="test", labels=labels)))
    (state / "state.json").write_text(json.dumps(dict(status="running", pid=os.getpid())))
    proc = subprocess.Popen([binary, "proxy", "--listen", "127.0.0.1:%d" % addr[1]],
                            stderr=subprocess.PIPE, start_new_session=True,
                            env=dict(os.environ, HUSK_HOME=str(home)))
    try:
        if b"listening" not in proc.stderr.readline():
            raise RuntimeError("proxy failed to start")
        with socket.create_connection(addr, timeout=8) as client:
            client.sendall(b"GET / HTTP/1.1\r\nHost: example.local\r\nConnection: close\r\n\r\n")
            with backend.accept()[0] as upstream:
                upstream.settimeout(8)
                upstream.recv(4096)
                return transfer(client, upstream, only_child(only_child(proc.pid)))
    finally:
        os.killpg(proc.pid, signal.SIGTERM)
        proc.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", default=str(ROOT / "target/husk"))
    parser.add_argument("--json", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=ROOT / "target") as tmp, socket.socket() as backend:
        report = json.dumps(measure(args.bin, Path(tmp), backend), indent=2)
        print(report)
        if args.json:
            args.json.write_text(report + "\n")
