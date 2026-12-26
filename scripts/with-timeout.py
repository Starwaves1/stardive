#!/usr/bin/env python3
"""Runs a command and stops it, with everything it started, after a time limit. Exits 124 on timeout, else as the command did.
Usage: scripts/with-timeout.py SECONDS COMMAND [ARGS...]   (0 seconds: no limit)"""
import os, signal, subprocess, sys, time

GRACE = 5  # seconds between SIGTERM and SIGKILL


class Interrupted(Exception):
    pass


def interrupted(signum, _frame):
    raise Interrupted(signum)


def groups(session):
    """Process groups in the session. SwiftPM starts its test helper in a group of its own, so the command's group isn't enough."""
    found = set()
    for pid in map(int, subprocess.run(["ps", "-axo", "pid="], capture_output=True, text=True).stdout.split()):
        try:
            if os.getsid(pid) == session:
                found.add(os.getpgid(pid))
        except OSError:
            pass  # exited since ps ran, or a zombie
    return found


def stop(proc):
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, signal.SIG_IGN)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        deadline = time.monotonic() + GRACE
        while (alive := groups(proc.pid)) and time.monotonic() < deadline:
            for group in alive:
                try:
                    os.killpg(group, sig)
                except (ProcessLookupError, PermissionError):
                    pass
            time.sleep(0.2)
            proc.poll()
        if not alive:
            return


def main():
    try:
        limit = float(sys.argv[1])
        command = sys.argv[2:]
        if not command or not 0 <= limit < float("inf"):
            raise ValueError
    except (IndexError, ValueError):
        sys.exit("usage: with-timeout.py SECONDS COMMAND [ARGS...] (SECONDS is 0 or more)")
    if limit == 0:
        os.execvp(command[0], command)
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, interrupted)
    # A session of its own makes the whole tree findable, but Ctrl-C no longer reaches it, so stop() handles that too.
    proc = subprocess.Popen(command, start_new_session=True)
    try:
        code = proc.wait(timeout=limit)
    except subprocess.TimeoutExpired:
        stop(proc)
        print(f"Timed out after {limit:g}s and was stopped: {' '.join(command[:2])}", file=sys.stderr)
        sys.exit(124)
    except Interrupted as e:
        stop(proc)
        sys.exit(128 + e.args[0])
    sys.exit(code if code >= 0 else 128 - code)


main()
