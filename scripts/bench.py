#!/usr/bin/env python3
"""Repeatable husk microbenchmark + optional regression gate.

Builds a tiny scratch image once, then times common CLI paths (process spawn,
container lifecycle, exec, image listing). Work dirs stay under target/ so the
overlayfs path is exercised like the integration tests.

Usage:
  scripts/bench.py [--bin PATH] [--runs N] [--warmup N]
                   [--json FILE] [--baseline FILE] [--check PERCENT]
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from bench_common import ROOT, find_cc, measure, run_cmd


def run(cmd, env, timeout=60):
    return run_cmd(cmd, env, timeout, True)


def wait_running(env, name, timeout=10.0):
    state = Path(env["HUSK_HOME"]) / "containers" / name / "state.json"
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if '"status":"running"' in state.read_text():
                return
        except OSError:
            pass
        time.sleep(0.005)
    sys.exit("container %s did not reach running" % name)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", default=str(ROOT / "target" / "husk"))
    parser.add_argument("--runs", type=int, default=10)
    parser.add_argument("--warmup", type=int, default=2)
    parser.add_argument("--json", dest="json_out", default="")
    parser.add_argument("--baseline", default="")
    parser.add_argument("--check", type=float, default=0.0, help="fail when mean regresses by more than this percent")
    args = parser.parse_args()

    binary = Path(args.bin)
    if not binary.is_file() or not os.access(binary, os.X_OK):
        sys.exit("husk binary not executable: %s (build with ./scripts/build-static.sh)" % binary)
    cc = find_cc()
    if not cc:
        sys.exit("no clang found: set CC or BLOOD_CC")

    (ROOT / "target").mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="husk-bench.", dir=ROOT / "target"))
    try:
        ctx = work / "ctx"
        ctx.mkdir()
        subprocess.run([cc, "-O2", "-static", str(ROOT / "tests/fixtures/hello.c"), "-o", str(ctx / "hello")], check=True)
        (ctx / "Dockerfile").write_text("FROM scratch\nCOPY hello /hello\nUSER 1000:1000\n")
        env = os.environ.copy()
        env["BPACK_STORE"] = str(work / "store")
        env["HUSK_HOME"] = str(work / "home")
        run([str(binary), "build", "-t", "bench:local", str(ctx)], env)

        def timed(steps):
            start = time.perf_counter()
            for cmd in steps:
                run(cmd, env)
            return (time.perf_counter() - start) * 1000.0

        def create_rm():
            return timed([[str(binary), "create", "--name", "bench-c", "bench:local", "/hello"],
                          [str(binary), "rm", "bench-c"]])

        def run_ephemeral():
            return run([str(binary), "run", "--rm", "--name", "bench-run", "bench:local", "/hello"], env)

        run([str(binary), "run", "-d", "--name", "bench-svc", "bench:local", "/hello", "sleep"], env)
        wait_running(env, "bench-svc")

        def exec_cmd():
            return run([str(binary), "exec", "bench-svc", "/hello"], env)

        def stop_start():
            return timed([[str(binary), "stop", "bench-svc"],
                          [str(binary), "start", "bench-svc"]])

        def stop_rm():
            elapsed = timed([[str(binary), "stop", "bench-svc"],
                             [str(binary), "rm", "bench-svc"],
                             [str(binary), "run", "-d", "--name", "bench-svc", "bench:local", "/hello", "sleep"]])
            wait_running(env, "bench-svc")
            return elapsed

        results = [
            measure("ps", lambda: run([str(binary), "ps"], env), args.runs, args.warmup),
            measure("create+rm", create_rm, args.runs, args.warmup),
            measure("run ephemeral", run_ephemeral, args.runs, args.warmup),
            measure("exec", exec_cmd, args.runs, args.warmup),
            measure("stop+start", stop_start, args.runs, args.warmup),
            measure("stop+rm+run -d", stop_rm, args.runs, args.warmup),
            measure("images", lambda: run([str(binary), "images"], env), args.runs, args.warmup),
        ]
        run([str(binary), "stop", "bench-svc"], env)
        run([str(binary), "rm", "bench-svc"], env)

        print("%-18s %10s %10s %10s %10s" % ("operation", "mean_ms", "median", "min", "max"))
        for row in results:
            print("%-18s %10.3f %10.3f %10.3f %10.3f" % (
                row["name"], row["mean_ms"], row["median_ms"], row["min_ms"], row["max_ms"]))

        payload = {"runs": args.runs, "warmup": args.warmup, "results": results}
        if args.json_out:
            Path(args.json_out).write_text(json.dumps(payload, indent=2) + "\n")
        if args.baseline:
            base = json.loads(Path(args.baseline).read_text())
            base_by_name = {r["name"]: r for r in base.get("results", [])}
            regressed = False
            for row in results:
                prev = base_by_name.get(row["name"])
                if not prev or prev.get("mean_ms", 0) <= 0:
                    continue
                pct = (row["mean_ms"] - prev["mean_ms"]) / prev["mean_ms"] * 100.0
                print("%-18s baseline=%8.3f delta=%+6.1f%%" % (row["name"], prev["mean_ms"], pct))
                if args.check > 0 and pct > args.check:
                    regressed = True
                    sys.stderr.write("REGRESSION: %s regressed %.1f%% (limit %.1f%%)\n" % (
                        row["name"], pct, args.check))
            if regressed:
                sys.exit(1)
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
