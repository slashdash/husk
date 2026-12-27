#!/usr/bin/env python3
"""Measure CLI scaling with bridge peers and large, local output files."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from bench_common import ROOT, measure, run_cmd


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", default=str(ROOT / "target/husk"))
    parser.add_argument("--peers", type=int, default=48)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--json", type=Path)
    args = parser.parse_args()
    if args.peers < 1 or args.runs < 1:
        parser.error("peers and runs must be positive")
    with tempfile.TemporaryDirectory(dir=ROOT / "target") as work:
        home = Path(work) / "home"
        ctx = Path(work) / "ctx"
        ctx.mkdir()
        (ctx / "data").write_text("state benchmark\n")
        (ctx / "Dockerfile").write_text("FROM scratch\nCOPY data /data\n")
        env = dict(os.environ, HUSK_HOME=str(home), BPACK_STORE=work + "/store")

        def run(*cmd):
            return run_cmd([args.bin, *cmd], env, 60, False)

        def create(name, network):
            return run("create", "--name", name, "--network", network, "state:local", "/unused")

        def cycle(network):
            return create("probe", network) + run("rm", "probe")

        run("build", "-t", "state:local", str(ctx))
        for i in range(args.peers):
            create("peer%d" % i, "bridge")
        rows = [measure("create+rm " + net, lambda: cycle(net), args.runs, 1)
                for net in ("bridge", "none")]
        log = home / "containers/peer0/output.log"
        with log.open("wb") as out:
            block = b"x" * (1 << 20)
            for _ in range(64):
                out.write(block)
        rows.append(measure("logs 64 MiB", lambda: run("logs", "peer0"), args.runs, 1))
        # Direct wait4 can include the Python parent's pre-exec RSS.
        time_bin = shutil.which("time")
        if time_bin:
            metric = Path(work) / "rss"
            subprocess.run([time_bin, "-f", "%M", "-o", metric, args.bin, "logs", "peer0"],
                           env=env, stdout=subprocess.DEVNULL, check=True, timeout=60)
            rows[-1]["rss_kib"] = int(metric.read_text())
        events = home / "events.jsonl"
        sample = events.read_bytes().splitlines(keepends=True)[0]
        events.write_bytes(sample * 25000)
        rows.append(measure("events 25k", lambda: run("events", "--filter", "type=volume"), args.runs, 1))
        report = json.dumps(dict(peers=args.peers, runs=args.runs, results=rows), indent=2)
        print(report)
        if args.json:
            args.json.write_text(report + "\n")


if __name__ == "__main__":
    main()
