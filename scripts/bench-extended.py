#!/usr/bin/env python3
"""Extended husk benchmarks: builds, concurrency, resources, network.

Complements `bench.py` (CLI/micro latency) with:
  * image build wall time + peak RSS for a small and a large-context build,
  * concurrent container start/stop/exec throughput,
  * per-container idle RSS and CPU while running,
  * rootless bridge request latency/throughput (when pasta/slirp4netns exists).

Usage:
  scripts/bench-extended.py [--bin target/husk] [--runs N]
                            [--warmup N] [--containers N] [--large-mb N]
                            [--json FILE]
"""
import argparse
import json
import os
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from bench_common import ROOT, find_cc

BWSERVER_C = r'''
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
int main(int argc, char **argv) {
    int port = argc > 1 ? atoi(argv[1]) : 8080;
    size_t total = argc > 2 ? (size_t)strtoull(argv[2], 0, 10) : 8u * 1024u * 1024u;
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return 1;
    int yes = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in a; memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_ANY);
    a.sin_port = htons((unsigned short)port);
    if (bind(s, (struct sockaddr *)&a, sizeof(a)) || listen(s, 8)) return 1;
    char buf[4096]; memset(buf, 'x', sizeof(buf));
    for (;;) {
        int c = accept(s, 0, 0);
        if (c < 0) continue;
        char req[64]; (void)read(c, req, sizeof(req));
        size_t sent = 0;
        while (sent < total) {
            size_t chunk = total - sent;
            if (chunk > sizeof(buf)) chunk = sizeof(buf);
            ssize_t n = send(c, buf, chunk, MSG_NOSIGNAL);
            if (n <= 0) break;
            sent += (size_t)n;
        }
        close(c);
    }
}
'''

SLEEPD_C = r'''
#include <signal.h>
#include <string.h>
#include <unistd.h>
static volatile sig_atomic_t stop = 0;
static void on_signal(int sig) { (void)sig; stop = 1; }
int main(void) {
    struct sigaction sa; memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigaction(SIGTERM, &sa, 0); sigaction(SIGINT, &sa, 0);
    while (!stop) pause();
    return 0;
}
'''


def run(cmd, env, timeout=180):
    p = subprocess.run(cmd, env=env, stdout=subprocess.DEVNULL,
                       stderr=subprocess.PIPE, timeout=timeout)
    if p.returncode != 0:
        sys.exit("command failed (%d): %s\n%s" % (
            p.returncode, " ".join(cmd), p.stderr.decode(errors="replace")))


def run_wait4(cmd, env, timeout=180):
    """Run a command and return (elapsed_ms, peak_rss_kb)."""
    time_bin = shutil.which("time") or ("/usr/bin/time" if os.path.exists("/usr/bin/time") else "")
    if time_bin:
        fd, metric_path = tempfile.mkstemp(prefix="rss.", dir="/tmp/opencode" if os.path.isdir("/tmp/opencode") else None)
        os.close(fd)
        try:
            start = time.perf_counter()
            p = subprocess.run([time_bin, "-f", "%M", "-o", metric_path] + list(cmd), env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=timeout)
            elapsed = (time.perf_counter() - start) * 1000.0
            if p.returncode != 0:
                sys.exit("command failed (%d): %s\n%s" % (
                    p.returncode, " ".join(cmd), p.stderr.decode(errors="replace")))
            try:
                rss = int(Path(metric_path).read_text().split()[-1])
            except (OSError, ValueError, IndexError):
                rss = 0
            return elapsed, rss
        finally:
            try:
                os.unlink(metric_path)
            except OSError:
                pass
    start = time.perf_counter()
    p = subprocess.Popen(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    pid, status, ru = os.wait4(p.pid, 0)
    elapsed = (time.perf_counter() - start) * 1000.0
    rc = os.waitstatus_to_exitcode(status)
    p.returncode = rc
    err = p.stderr.read().decode(errors="replace")
    p.stderr.close()
    if rc != 0:
        sys.exit("command failed (%d): %s\n%s" % (rc, " ".join(cmd), err))
    return elapsed, ru.ru_maxrss


def wait_running(env, name, timeout=15.0):
    path = Path(env["HUSK_HOME"]) / "containers" / name / "state.json"
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if '"status":"running"' in path.read_text():
                return
        except OSError:
            pass
        time.sleep(0.002)
    raise RuntimeError("container %s did not reach running" % name)


def wait_all_running(env, names, timeout=20.0):
    deadline = time.time() + timeout
    pending = list(names)
    while pending and time.time() < deadline:
        pending = [n for n in pending
                   if not (Path(env["HUSK_HOME"]) / "containers" / n / "state.json")
                   .read_text(errors="ignore").find('"status":"running"') >= 0]
        if pending:
            time.sleep(0.002)
    if pending:
        raise RuntimeError("containers did not reach running: %s" % ", ".join(pending))


def proc_rss_kb(pid):
    try:
        for line in Path("/proc/%d/status" % pid).read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    except OSError:
        pass
    return 0


def proc_cpu_ticks(pid):
    try:
        text = Path("/proc/%d/stat" % pid).read_text()
        close = text.rfind(")")
        fields = text[close + 2:].split()
        return int(fields[11]) + int(fields[12])
    except (OSError, IndexError, ValueError):
        return 0


def proc_start(pid):
    try:
        text = Path("/proc/%d/stat" % pid).read_text()
        close = text.rfind(")")
        return int(text[close + 2:].split()[19])
    except (OSError, IndexError, ValueError):
        return 0


def pid_from_file(path):
    try:
        first = Path(path).read_text().split()[0]
        return int(first)
    except (OSError, IndexError, ValueError):
        return 0


def container_pids(home, name):
    base = Path(home) / "containers" / name
    out = []
    for leaf in ("pid", "supervisor"):
        pid = pid_from_file(base / leaf)
        if pid > 0:
            out.append(pid)
    return out


def free_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=str(ROOT / "target" / "husk"))
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--warmup", type=int, default=1)
    ap.add_argument("--containers", type=int, default=8)
    ap.add_argument("--large-mb", type=int, default=64)
    ap.add_argument("--json", dest="json_out", default="")
    args = ap.parse_args()

    binary = str(Path(args.bin).resolve())
    if not os.access(binary, os.X_OK):
        sys.exit("husk binary not executable: %s" % binary)
    cc = find_cc()
    if not cc:
        sys.exit("no clang found: set CC or BLOOD_CC")
    (ROOT / "target").mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="husk-xbench.", dir=ROOT / "target"))
    results = {}
    try:
        ctx = work / "ctx"
        ctx.mkdir()
        fixtures = {
            "hello": ROOT / "tests/fixtures/hello.c",
            "netserver": ROOT / "tests/fixtures/netserver.c",
            "netclient": ROOT / "tests/fixtures/netclient.c",
        }
        for name, src in fixtures.items():
            subprocess.run([cc, "-O2", "-static", str(src), "-o", str(ctx / name)], check=True)
        (ctx / "sleepd.c").write_text(SLEEPD_C)
        subprocess.run([cc, "-O2", "-static", str(ctx / "sleepd.c"), "-o", str(ctx / "sleepd")], check=True)
        (ctx / "bwserver.c").write_text(BWSERVER_C)
        subprocess.run([cc, "-O2", "-static", str(ctx / "bwserver.c"), "-o", str(ctx / "bwserver")], check=True)
        (ctx / "Dockerfile").write_text(
            "FROM scratch\nCOPY hello /hello\nCOPY sleepd /sleepd\nCOPY netserver /netserver\n"
            "COPY netclient /netclient\nCOPY bwserver /bwserver\nUSER 1000:1000\n")

        env = os.environ.copy()
        env["BPACK_STORE"] = str(work / "store")
        env["HUSK_HOME"] = str(work / "home")
        run([binary, "build", "-t", "xbench:local", str(ctx)], env)

        # ---- build benchmarks ----
        def build_bench(src_dir, tag):
            samples = []
            for i in range(args.warmup + args.runs):
                ms, rss = run_wait4([binary, "build", "-t", tag, str(src_dir)], env)
                if i >= args.warmup:
                    samples.append((ms, rss))
            return {
                "mean_ms": round(statistics.mean(s[0] for s in samples), 3),
                "median_ms": round(statistics.median(s[0] for s in samples), 3),
                "min_ms": round(min(s[0] for s in samples), 3),
                "max_ms": round(max(s[0] for s in samples), 3),
                "peak_rss_kb": max(s[1] for s in samples),
                "runs": len(samples),
            }

        small_src = work / "small"
        small_src.mkdir()
        (small_src / "hello").write_bytes((ctx / "hello").read_bytes())
        (small_src / "Dockerfile").write_text("FROM scratch\nCOPY hello /hello\n")
        results["build_small"] = build_bench(small_src, "xbench-small:local")

        large_src = work / "large"
        large_src.mkdir()
        (large_src / "payload.bin").write_bytes(os.urandom(args.large_mb * 1024 * 1024))
        (large_src / "Dockerfile").write_text("FROM scratch\nCOPY payload.bin /payload.bin\n")
        results["build_large"] = build_bench(large_src, "xbench-large:local")
        results["build_large"]["input_mb"] = args.large_mb

        many_src = work / "many"
        (many_src / "files").mkdir(parents=True)
        for i in range(2000):
            (many_src / "files" / ("f%04d" % i)).write_text("x")
        (many_src / "Dockerfile").write_text("FROM scratch\nCOPY files /files\n")
        results["build_many_files"] = build_bench(many_src, "xbench-many:local")
        results["build_many_files"]["files"] = 2000

        # ---- concurrency benchmarks ----
        n = args.containers
        names = ["xbench-c%d" % i for i in range(n)]
        for name in names:
            run([binary, "create", "--name", name, "xbench:local", "/sleepd"], env)

        def start_all():
            start = time.perf_counter()
            procs = [subprocess.Popen([binary, "start", name], env=env,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                     for name in names]
            errs = []
            for name, p in zip(names, procs):
                p.wait()
                if p.returncode != 0:
                    errs.append((name, p.returncode, p.stderr.read().decode(errors="replace")))
                p.stderr.close()
            if errs:
                raise RuntimeError("concurrent start failed: %r" % (errs[:2],))
            wait_all_running(env, names)
            return (time.perf_counter() - start) * 1000.0

        def stop_all():
            start = time.perf_counter()
            procs = [subprocess.Popen([binary, "stop", name], env=env,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                     for name in names]
            errs = []
            for name, p in zip(names, procs):
                p.wait()
                if p.returncode != 0:
                    errs.append((name, p.returncode, p.stderr.read().decode(errors="replace")))
                p.stderr.close()
            if errs:
                raise RuntimeError("concurrent stop failed: %r" % (errs[:2],))
            return (time.perf_counter() - start) * 1000.0

        for _ in range(args.warmup):
            start_all()
            stop_all()
        start_samples = []
        for _ in range(args.runs):
            start_samples.append(start_all())
            stop_all()
        results["concurrent_start_all"] = {
            "containers": n,
            "mean_ms": round(statistics.mean(start_samples), 3),
            "median_ms": round(statistics.median(start_samples), 3),
            "mean_ms_per_container": round(statistics.mean(start_samples) / n, 3),
            "runs": len(start_samples),
        }

        # Leave the containers running for exec/idle/stop measurements.
        start_all()

        def exec_all():
            start = time.perf_counter()
            procs = [subprocess.Popen([binary, "exec", name, "/hello"], env=env,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                     for name in names]
            errs = []
            for name, p in zip(names, procs):
                p.wait()
                if p.returncode != 0:
                    errs.append((name, p.returncode, p.stderr.read().decode(errors="replace")))
                p.stderr.close()
            if errs:
                raise RuntimeError("concurrent exec failed: %r" % (errs[:2],))
            return (time.perf_counter() - start) * 1000.0

        exec_samples = [exec_all() for _ in range(args.warmup)]
        exec_samples = [exec_all() for _ in range(args.runs)]
        results["concurrent_exec_all"] = {
            "execs": n,
            "mean_ms": round(statistics.mean(exec_samples), 3),
            "ops_per_sec": round(n * 1000.0 / statistics.mean(exec_samples), 1),
            "runs": len(exec_samples),
        }

        # ---- idle resource overhead while running ----
        pids = []
        for name in names:
            pids.extend(container_pids(env["HUSK_HOME"], name))
        ticks0 = sum(proc_cpu_ticks(p) for p in pids)
        hz = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
        time.sleep(1.0)
        ticks1 = sum(proc_cpu_ticks(p) for p in pids)
        rss = sum(proc_rss_kb(p) for p in pids)
        results["idle_resources"] = {
            "containers": n,
            "sampled_processes": len(pids),
            "total_rss_kb": rss,
            "rss_kb_per_container": round(rss / n, 1),
            "cpu_percent_per_container": round((ticks1 - ticks0) / hz * 100.0 / n, 3),
        }

        stop_samples = []
        for i in range(args.runs):
            if i > 0:
                start_all()
            stop_samples.append(stop_all())
        results["concurrent_stop_all"] = {
            "containers": n,
            "mean_ms": round(statistics.mean(stop_samples), 3),
            "median_ms": round(statistics.median(stop_samples), 3),
            "mean_ms_per_container": round(statistics.mean(stop_samples) / n, 3),
            "runs": len(stop_samples),
        }
        for name in names:
            run([binary, "rm", name], env)

        # ---- run ephemeral peak memory ----
        samples = []
        for i in range(args.warmup + args.runs):
            ms, rss = run_wait4([binary, "run", "--rm", "--name", "xbench-run",
                                 "xbench:local", "/hello"], env)
            if i >= args.warmup:
                samples.append((ms, rss))
        results["run_ephemeral"] = {
            "mean_ms": round(statistics.mean(s[0] for s in samples), 3),
            "peak_rss_kb": max(s[1] for s in samples),
            "runs": len(samples),
        }

        # ---- network latency/throughput (rootless bridge when available) ----
        helper = shutil.which("pasta") or shutil.which("slirp4netns")
        if not helper:
            results["network"] = {"skipped": "pasta/slirp4netns not on PATH"}
        else:
            net_names = ["xbench-netsrv", "xbench-bwsrv"]
            try:
                run([binary, "network", "create", "xbench-net"], env)
                lat_port = free_port()
                run([binary, "run", "-d", "--name", "xbench-netsrv", "--network", "xbench-net",
                     "-p", "%d:8080" % lat_port, "xbench:local", "/netserver", "8080"], env)
                wait_running(env, "xbench-netsrv")
                # Warm the published port and measure small request latency.
                def request_once(port):
                    s = socket.create_connection(("127.0.0.1", port), timeout=10)
                    try:
                        s.sendall(b"GET / HTTP/1.0\r\n\r\n")
                        data = b""
                        try:
                            while True:
                                b = s.recv(4096)
                                if not b:
                                    break
                                data += b
                        except ConnectionResetError:
                            pass
                        return data
                    finally:
                        s.close()
                ready = False
                deadline = time.time() + 10
                while time.time() < deadline:
                    try:
                        if request_once(lat_port):
                            ready = True
                            break
                    except OSError:
                        pass
                    time.sleep(0.02)
                if not ready:
                    raise RuntimeError("published netserver did not become ready")
                for _ in range(10):
                    request_once(lat_port)
                lat_samples = []
                for _ in range(200):
                    t0 = time.perf_counter()
                    request_once(lat_port)
                    lat_samples.append((time.perf_counter() - t0) * 1000.0)
                results["network"] = {
                    "helper": Path(helper).name,
                    "request_latency_ms_mean": round(statistics.mean(lat_samples), 3),
                    "request_latency_ms_median": round(statistics.median(lat_samples), 3),
                    "requests_per_sec": round(1000.0 / statistics.mean(lat_samples), 1),
                }
                bw_port = free_port()
                payload_bytes = 8 * 1024 * 1024
                run([binary, "run", "-d", "--name", "xbench-bwsrv", "--network", "xbench-net",
                     "-p", "%d:8080" % bw_port, "xbench:local", "/bwserver", "8080", str(payload_bytes)], env)
                wait_running(env, "xbench-bwsrv")
                warm_ready = False
                deadline = time.time() + 10
                while time.time() < deadline:
                    try:
                        ws = socket.create_connection(("127.0.0.1", bw_port), timeout=2)
                        ws.sendall(b"x")
                        ws.settimeout(2)
                        first = ws.recv(1)
                        ws.close()
                        if first:
                            warm_ready = True
                            break
                    except OSError:
                        pass
                    time.sleep(0.02)
                if not warm_ready:
                    raise RuntimeError("published bwserver did not become ready")
                rate_samples = []
                for _ in range(3):
                    s = socket.create_connection(("127.0.0.1", bw_port), timeout=10)
                    try:
                        s.sendall(b"x")
                        t0 = time.perf_counter()
                        got = 0
                        try:
                            while got < payload_bytes:
                                b = s.recv(65536)
                                if not b:
                                    break
                                got += len(b)
                        except ConnectionResetError:
                            pass
                        elapsed = time.perf_counter() - t0
                        if got != payload_bytes:
                            raise RuntimeError("short network transfer: %d/%d" % (got, payload_bytes))
                        rate_samples.append(payload_bytes / elapsed / (1024.0 * 1024.0))
                    finally:
                        s.close()
                results["network"]["tcp_throughput_mb_s"] = round(statistics.median(rate_samples), 2)
                results["network"]["payload_mb"] = payload_bytes // (1024 * 1024)
            finally:
                for cname in ("xbench-netsrv", "xbench-bwsrv"):
                    subprocess.run([binary, "stop", cname], env=env,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    subprocess.run([binary, "rm", "-f", cname], env=env,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                subprocess.run([binary, "network", "rm", "xbench-net"], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        # ---- report ----
        print("build_small: %.3f ms (peak %d KiB)" % (
            results["build_small"]["mean_ms"], results["build_small"]["peak_rss_kb"]))
        print("build_large (%d MiB): %.3f ms (peak %d KiB)" % (
            args.large_mb, results["build_large"]["mean_ms"], results["build_large"]["peak_rss_kb"]))
        print("build_many_files (2000): %.3f ms (peak %d KiB)" % (
            results["build_many_files"]["mean_ms"], results["build_many_files"]["peak_rss_kb"]))
        print("concurrent_start_all (%d): %.3f ms total, %.3f ms/container" % (
            n, results["concurrent_start_all"]["mean_ms"],
            results["concurrent_start_all"]["mean_ms_per_container"]))
        print("concurrent_exec_all (%d): %.3f ms total, %.1f exec/s" % (
            n, results["concurrent_exec_all"]["mean_ms"], results["concurrent_exec_all"]["ops_per_sec"]))
        print("idle_resources: %d KiB/container, %.3f%% CPU/container" % (
            results["idle_resources"]["rss_kb_per_container"],
            results["idle_resources"]["cpu_percent_per_container"]))
        print("concurrent_stop_all (%d): %.3f ms total, %.3f ms/container" % (
            n, results["concurrent_stop_all"]["mean_ms"],
            results["concurrent_stop_all"]["mean_ms_per_container"]))
        print("run_ephemeral: %.3f ms (peak %d KiB)" % (
            results["run_ephemeral"]["mean_ms"], results["run_ephemeral"]["peak_rss_kb"]))
        if "skipped" in results["network"]:
            print("network: skipped (%s)" % results["network"]["skipped"])
        else:
            print("network (%s): %.3f ms/request (%.1f req/s), %.2f MiB/s" % (
                results["network"]["helper"], results["network"]["request_latency_ms_mean"],
                results["network"]["requests_per_sec"], results["network"]["tcp_throughput_mb_s"]))

        if args.json_out:
            Path(args.json_out).write_text(json.dumps({
                "runs": args.runs, "warmup": args.warmup, "containers": n,
                "results": results,
            }, indent=2) + "\n")
            print("wrote %s" % args.json_out, file=sys.stderr)
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
