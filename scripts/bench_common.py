"""Shared helpers for bench.py and bench-compare.py."""
import os
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def find_cc():
    for candidate in (os.environ.get("CC"), os.environ.get("BLOOD_CC")):
        if candidate and shutil.which(candidate):
            return shutil.which(candidate)
    found = shutil.which("clang")
    if found:
        return found
    for candidate in ("~/.local/bin/blood-clang", "~/.local/llvm/bin/clang"):
        path = Path(candidate).expanduser()
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
    return None


def run_cmd(cmd, env, timeout, fatal):
    start = time.perf_counter()
    proc = subprocess.run(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=timeout)
    elapsed = (time.perf_counter() - start) * 1000.0
    if proc.returncode != 0:
        sys.stderr.write("command failed (%d): %s\n%s\n" % (
            proc.returncode, " ".join(cmd), proc.stderr.decode(errors="replace")))
        if fatal:
            sys.exit(1)
        raise RuntimeError("command failed")
    return elapsed


def measure(label, fn, runs, warmup):
    for _ in range(warmup):
        fn()
    samples = [fn() for _ in range(runs)]
    return {
        "name": label,
        "mean_ms": round(statistics.mean(samples), 3),
        "median_ms": round(statistics.median(samples), 3),
        "min_ms": round(min(samples), 3),
        "max_ms": round(max(samples), 3),
    }
