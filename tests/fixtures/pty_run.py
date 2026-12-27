#!/usr/bin/env python3
"""Run a command in a fresh pty with a fixed window size and print its output.
Usage: pty_run.py ROWS COLS -- COMMAND [ARGS...]
"""
import fcntl, os, pty, struct, sys, termios

if len(sys.argv) < 5 or sys.argv[3] != "--":
    sys.exit("usage: pty_run.py ROWS COLS -- COMMAND [ARGS...]")
rows, cols = int(sys.argv[1]), int(sys.argv[2])
cmd = sys.argv[4:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
out = b""
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
os.write(1, out)
try:
    _, status = os.waitpid(pid, 0)
except ChildProcessError:
    status = 0
if os.WIFEXITED(status):
    sys.exit(os.WEXITSTATUS(status))
if os.WIFSIGNALED(status):
    sys.exit(128 + os.WTERMSIG(status))
sys.exit(1)
