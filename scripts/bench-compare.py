#!/usr/bin/env python3
"""Compare husk's CLI/container lifecycle latency against Docker.

Runs the same scratch-image operations with both runtimes and reports per-op
milliseconds and a speedup ratio (docker_ms / husk_ms; >1 means husk is
faster). The image is built once per runtime and warmed before timing.

By default this uses an already-working Docker daemon (DOCKER_HOST or the local
socket). Pass --docker-rootless to launch an isolated rootless Docker daemon
under target/ with its own socket, data root, and state dir. If the system
socket is not accessible and rootless tools are available, it auto-launches an
isolated rootless daemon as a non-root user.

Usage:
  scripts/bench-compare.py [--bin target/husk] [--runs N] [--warmup N]
                           [--docker-host unix:///path/sock]
                           [--docker-rootless] [--json FILE]
                           [--network none|bridge]
"""
import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from bench_common import ROOT, find_cc, measure, run_cmd


def run(cmd, env, timeout=120):
    return run_cmd(cmd, env, timeout, False)


def cleanup_quiet(cmd, env):
    try:
        subprocess.run(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    except Exception:
        pass


def wait_husk_running(env, name, timeout=15.0):
    state = Path(env["HUSK_HOME"]) / "containers" / name / "state.json"
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if '"status":"running"' in state.read_text():
                return
        except OSError:
            pass
        time.sleep(0.002)
    raise RuntimeError("husk container %s did not reach running" % name)


def wait_docker_running(docker, env, name, timeout=15.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        proc = subprocess.run([docker, "inspect", "--format", "{{.State.Running}}", name],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if proc.returncode == 0 and proc.stdout.strip() == b"true":
            return
        time.sleep(0.01)
    raise RuntimeError("docker container %s did not reach running" % name)


def run_suite(cli, image, network, env, runs, warmup, wait_running):
    def timed(steps):
        start = time.perf_counter()
        for cmd in steps:
            run(cmd, env)
        return (time.perf_counter() - start) * 1000.0

    def create_rm():
        return timed([[cli, "create", "--name", "bench-c", "--network", network, image, "/hello"],
                      [cli, "rm", "bench-c"]])

    def run_ephemeral():
        return run([cli, "run", "--rm", "--name", "bench-run", "--network", network, image, "/hello"], env)

    run([cli, "run", "-d", "--name", "bench-svc", "--network", network, image, "/sleepd"], env)
    wait_running("bench-svc")

    def exec_cmd():
        return run([cli, "exec", "bench-svc", "/hello"], env)

    def stop_start():
        return timed([[cli, "stop", "bench-svc"],
                      [cli, "start", "bench-svc"]])

    def stop_rm():
        elapsed = timed([[cli, "stop", "bench-svc"],
                         [cli, "rm", "bench-svc"],
                         [cli, "run", "-d", "--name", "bench-svc", "--network", network, image, "/sleepd"]])
        wait_running("bench-svc")
        return elapsed

    steps = [
        ("ps", lambda: run([cli, "ps"], env)),
        ("create+rm", create_rm),
        ("run ephemeral", run_ephemeral),
        ("exec", exec_cmd),
        ("stop+start", stop_start),
        ("stop+rm+run -d", stop_rm),
        ("images", lambda: run([cli, "images"], env)),
    ]
    results = [measure(name, fn, runs, warmup) for name, fn in steps]
    cleanup_quiet([cli, "stop", "bench-svc"], env)
    cleanup_quiet([cli, "rm", "-f", "bench-svc"], env)
    cleanup_quiet([cli, "rm", "-f", "bench-c"], env)
    cleanup_quiet([cli, "rm", "-f", "bench-run"], env)
    return results


def docker_accessible(docker, env):
    try:
        proc = subprocess.run([docker, "info"], env=env, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=10)
        return proc.returncode == 0
    except Exception:
        return False


def kill_processes_with_path(path):
    target = str(Path(path).resolve())
    killed = []
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit():
            continue
        try:
            raw = (entry / "cmdline").read_bytes()
        except OSError:
            continue
        if target.encode() in raw:
            try:
                os.kill(int(entry.name), signal.SIGKILL)
                killed.append(int(entry.name))
            except OSError:
                pass
    return killed


def start_rootless_docker(work):
    if os.geteuid() == 0:
        raise RuntimeError("rootless Docker must be started as a non-root user")
    script = shutil.which("dockerd-rootless.sh") or "/usr/bin/dockerd-rootless.sh"
    if not Path(script).exists():
        raise RuntimeError("dockerd-rootless.sh not found; install docker-ce-rootless-extras")
    if not shutil.which("rootlesskit"):
        raise RuntimeError("rootlesskit not found; install docker-ce-rootless-extras")
    env = os.environ.copy()
    prepend = []
    pasta = ROOT / "target/test-tools/usr/bin/pasta"
    slirp = ROOT / "target/test-tools/slirp-bin/slirp4netns"
    if shutil.which("pasta", path=env.get("PATH", "")) is None and pasta.exists():
        prepend.append(str(pasta.parent))
    if shutil.which("slirp4netns", path=env.get("PATH", "")) is None and slirp.exists():
        prepend.append(str(slirp.parent))
    if prepend:
        env["PATH"] = ":".join(prepend + [env.get("PATH", "")])
    net = "pasta" if shutil.which("pasta", path=env.get("PATH", "")) else (
        "slirp4netns" if shutil.which("slirp4netns", path=env.get("PATH", "")) else "")
    if not net:
        raise RuntimeError("rootless Docker needs pasta or slirp4netns on PATH")
    socket = work / "docker.sock"
    env.update({
        "DOCKERD_ROOTLESS_ROOTLESSKIT_STATE_DIR": str(work / "rootlesskit"),
        "CONTAINERD_ROOTLESS_ROOTLESSKIT_STATE_DIR": str(work / "containerd-rootlesskit"),
        "DOCKERD_ROOTLESS_ROOTLESSKIT_NET": net,
        "DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER": "implicit" if net == "pasta" else "builtin",
        "DOCKERD_ROOTLESS_ROOTLESSKIT_DETACH_NETNS": "false",
        "DOCKERD_ROOTLESS_ROOTLESSKIT_DISABLE_HOST_LOOPBACK": "false",
        "XDG_RUNTIME_DIR": env.get("XDG_RUNTIME_DIR") or "/run/user/%d" % os.getuid(),
    })
    log_path = work / "dockerd.log"
    log = open(log_path, "wb")
    cmd = [
        script,
        "--data-root", str(work / "docker-data"),
        "--exec-root", str(work / "docker-exec"),
        "--pidfile", str(work / "dockerd.pid"),
        "-H", "unix://%s" % socket,
        "--iptables=false", "--ip6tables=false",
    ]
    proc = subprocess.Popen(cmd, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    deadline = time.time() + 30.0
    while time.time() < deadline:
        if proc.poll() is not None:
            log.close()
            tail = log_path.read_text(errors="replace")[-2000:]
            raise RuntimeError("rootless dockerd exited (%d):\n%s" % (proc.returncode, tail))
        if socket.exists():
            test_env = env.copy()
            test_env["DOCKER_HOST"] = "unix://%s" % socket
            if docker_accessible("docker", test_env):
                return proc, test_env, log, net
        time.sleep(0.1)
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except OSError:
        pass
    log.close()
    tail = log_path.read_text(errors="replace")[-2000:]
    raise RuntimeError("rootless dockerd did not become ready:\n%s" % tail)


def stop_rootless_docker(proc, log, work):
    if log:
        try:
            log.close()
        except Exception:
            pass
    if proc is not None:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
        except OSError:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
            except OSError:
                pass
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
    # Make sure rootlesskit/dockerd/containerd workers under this work dir exit.
    for _ in range(50):
        killed = kill_processes_with_path(work)
        if not killed:
            break
        time.sleep(0.1)
    time.sleep(0.2)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", default=str(ROOT / "target" / "husk"))
    parser.add_argument("--runs", type=int, default=10)
    parser.add_argument("--warmup", type=int, default=2)
    parser.add_argument("--docker-host", default="")
    parser.add_argument("--docker-rootless", action="store_true")
    parser.add_argument("--network", choices=("none", "bridge"), default="none")
    parser.add_argument("--json", dest="json_out", default="")
    args = parser.parse_args()

    binary = str(Path(args.bin).resolve())
    if not os.access(binary, os.X_OK):
        sys.exit("husk binary not executable: %s" % binary)
    docker = shutil.which("docker")
    if not docker:
        sys.exit("docker CLI not found")
    cc = find_cc()
    if not cc:
        sys.exit("no clang found: set CC or BLOOD_CC")

    base_env = os.environ.copy()
    if args.docker_host:
        base_env["DOCKER_HOST"] = args.docker_host
    use_rootless = args.docker_rootless or not docker_accessible(docker, base_env)
    if use_rootless and args.docker_host:
        sys.exit("--docker-host and rootless auto-launch are mutually exclusive")

    (ROOT / "target").mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="bd.", dir=ROOT / "target"))
    docker_proc = None
    docker_log = None
    success = False
    try:
        if use_rootless:
            docker_proc, docker_env, docker_log, net_helper = start_rootless_docker(work)
            print("rootless Docker started (network helper: %s, socket: %s)" % (
                net_helper, docker_env["DOCKER_HOST"]), file=sys.stderr)
        else:
            docker_env = base_env.copy()
            docker_env.setdefault("DOCKER_HOST", "unix:///var/run/docker.sock")

        ctx = work / "ctx"
        ctx.mkdir(parents=True)
        subprocess.run([cc, "-O2", "-static", str(ROOT / "tests/fixtures/hello.c"),
                        "-o", str(ctx / "hello")], check=True)
        sleepd_c = ctx / "sleepd.c"
        sleepd_c.write_text(
            "#include <signal.h>\n#include <string.h>\n#include <unistd.h>\n"
            "static volatile sig_atomic_t stop = 0;\n"
            "static void on_signal(int sig) { (void)sig; stop = 1; }\n"
            "int main(void) {\n"
            "  struct sigaction sa; memset(&sa, 0, sizeof(sa));\n"
            "  sa.sa_handler = on_signal;\n"
            "  sigaction(SIGTERM, &sa, 0); sigaction(SIGINT, &sa, 0);\n"
            "  while (!stop) pause();\n"
            "  return 0;\n"
            "}\n")
        subprocess.run([cc, "-O2", "-static", str(sleepd_c), "-o", str(ctx / "sleepd")], check=True)
        sleepd_c.unlink()
        (ctx / "Dockerfile").write_text(
            "FROM scratch\nCOPY hello /hello\nCOPY sleepd /sleepd\nUSER 1000:1000\n")

        blood_env = base_env.copy()
        blood_env["BPACK_STORE"] = str(work / "husk-store")
        blood_env["HUSK_HOME"] = str(work / "husk-home")
        run([binary, "build", "-t", "bench-husk:local", str(ctx)], blood_env)
        run([docker, "build", "-t", "bench-docker:local", str(ctx)], docker_env)
        run([binary, "run", "--rm", "--network", args.network, "bench-husk:local", "/hello"], blood_env)
        run([docker, "run", "--rm", "--network", args.network, "bench-docker:local", "/hello"], docker_env)

        blood_results = run_suite(binary, "bench-husk:local", args.network, blood_env, args.runs, args.warmup,
                                  lambda name: wait_husk_running(blood_env, name))
        docker_results = run_suite(docker, "bench-docker:local", args.network, docker_env, args.runs, args.warmup,
                                   lambda name: wait_docker_running(docker, docker_env, name))

        blood_by_name = {r["name"]: r for r in blood_results}
        docker_by_name = {r["name"]: r for r in docker_results}
        print("%-18s %12s %12s %10s" % ("operation", "husk_ms", "docker_ms", "speedup"))
        combined = []
        for row in blood_results:
            name = row["name"]
            drow = docker_by_name[name]
            speedup = drow["mean_ms"] / row["mean_ms"] if row["mean_ms"] > 0 else 0.0
            print("%-18s %12.3f %12.3f %9.2fx" % (name, row["mean_ms"], drow["mean_ms"], speedup))
            combined.append({
                "name": name,
                "husk": row,
                "docker": drow,
                "docker_over_husk": round(speedup, 3),
            })
        payload = {
            "runs": args.runs,
            "warmup": args.warmup,
            "network": args.network,
            "docker_mode": "rootless" if use_rootless else "existing",
            "husk_version": subprocess.run([binary, "--version"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True).stderr.strip(),
            "docker_client_version": subprocess.run([docker, "version", "--format", "{{.Client.Version}}"],
                                                    env=docker_env, stdout=subprocess.PIPE, text=True).stdout.strip(),
            "docker_server_version": subprocess.run([docker, "version", "--format", "{{.Server.Version}}"],
                                                    env=docker_env, stdout=subprocess.PIPE, text=True).stdout.strip(),
            "results": combined,
        }
        if use_rootless:
            payload["rootless_network_helper"] = net_helper
        if args.json_out:
            Path(args.json_out).write_text(json.dumps(payload, indent=2) + "\n")
            print("wrote %s" % args.json_out, file=sys.stderr)
        success = True
    finally:
        if use_rootless:
            stop_rootless_docker(docker_proc, docker_log, work)
        if success:
            for _ in range(30):
                subprocess.run(["chmod", "-R", "u+rwx", str(work)],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                shutil.rmtree(work, ignore_errors=True)
                if not work.exists():
                    break
                time.sleep(0.1)
        else:
            print("kept work dir for debugging: %s" % work, file=sys.stderr)
            if (work / "dockerd.log").exists():
                print("last dockerd log lines:\n" + (work / "dockerd.log").read_text(errors="replace")[-2000:],
                      file=sys.stderr)


if __name__ == "__main__":
    main()
